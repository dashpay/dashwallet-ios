import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ShieldedAddressSectionViewModelTests: XCTestCase {
    typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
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

    private func reading(_ address: ShieldedAddressReading.Address, otherFields: Bool = true)
        -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: true, hasOtherFields: otherFields))
    }

    private let storeReader = FakeReader()
    private let authorizer = FakeAuthorizer()
    private let writer = RecordingWriter()
    private lazy var store = ProfileShieldedAddressStore(reader: storeReader, authorizer: authorizer, writer: writer)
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

    // MARK: - Open and close reported to the store

    func testAnOpeningWhoseModelGoesAwayWithoutOnDisappearIsClosed() async {
        var sut: ProfileShieldedAddressSectionViewModel? = await opened(reading(.own))
        XCTAssertTrue(store.isProfileOpen)
        sut = nil
        await settle()
        XCTAssertFalse(store.isProfileOpen, "a My Profile that is gone kept the automatic publish waiting")

        var closed: ProfileShieldedAddressSectionViewModel? = await opened(reading(.own))
        closed?.onDisappear()
        let other = await opened(reading(.own))
        closed = nil
        await settle()
        XCTAssertTrue(store.isProfileOpen, "a closed opening was closed twice and ended another one")
        other.onDisappear()
    }

    func testEachOpeningIsReportedToTheStoreOnceAndEveryCloseEndsIt() async {
        store.setScope(scope())
        let sut = viewModel()
        XCTAssertFalse(store.isProfileOpen)
        sut.onAppear()
        XCTAssertTrue(store.isProfileOpen, "an open section was not reported, so the automatic publish would write")
        sut.onAppear()
        sut.onDisappear()
        XCTAssertFalse(store.isProfileOpen, "a second onAppear of one opening was counted twice")
        sut.onDisappear()
        XCTAssertFalse(store.isProfileOpen)
        sut.onAppear()
        XCTAssertTrue(store.isProfileOpen, "a close without an opening ate the next opening")
        sut.onDisappear()
        XCTAssertFalse(store.isProfileOpen)
    }

    func testAnotherIdentityWhileOpenKeepsTheSectionOpen() async {
        let sut = await opened(reading(.own))
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertTrue(store.isProfileOpen)
        sut.onDisappear()
        XCTAssertFalse(store.isProfileOpen)
    }

    func testTwoSectionsKeepTheStoreOpenUntilBothClose() async {
        store.setScope(scope())
        let first = viewModel()
        let second = viewModel()
        first.onAppear()
        second.onAppear()
        first.onDisappear()
        XCTAssertTrue(store.isProfileOpen)
        second.onDisappear()
        XCTAssertFalse(store.isProfileOpen)
    }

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
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.actions, [.checkAgain])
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

    /// An unconfirmed publish whose reopening read (automatic) is running, unanswered.
    private func unconfirmedWithAnAutomaticReadRunning() async -> ProfileShieldedAddressSectionViewModel {
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        sut.onDisappear()
        sut.onAppear()
        await settle()
        XCTAssertTrue(sut.display.isUsable(.checkAgain))
        return sut
    }

    func testCheckAgainDuringAnAutomaticReadGetsOneReadSentAfterTheTapAndOnlyThatOneEndsTheMarkOnAnotherState() async {
        let sut = await unconfirmedWithAnAutomaticReadRunning()
        let before = sectionReader.reads.count
        sut.checkAgain()
        sut.checkAgain()
        sut.checkAgain()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, before, "a tap started a read beside the running one")
        // The automatic read's answer was sent before the tap: it never ends the mark on another state.
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        XCTAssertEqual(sectionReader.reads.count, before + 1, "the taps did not get exactly one read of their own")
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testAQueuedCheckAgainNeedsNoReadOnceTheAutomaticReadShowsTheTarget() async {
        let sut = await unconfirmedWithAnAutomaticReadRunning()
        let before = sectionReader.reads.count
        sut.checkAgain()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, before)
    }

    func testClosingDropsAQueuedCheckAgain() async {
        let sut = await unconfirmedWithAnAutomaticReadRunning()
        let before = sectionReader.reads.count
        sut.checkAgain()
        sut.onDisappear()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sectionReader.reads.count, before)
        XCTAssertEqual(store.state(for: scope()), .unconfirmed(target: .own))
    }

    // A scope change, a new SDK manager of the same identity included, drops a pending Check again: the mark stays
    // with Check again offered, so nothing is shown that was not read and the user can ask again.
    func testANewSDKManagerDropsAPendingCheckAgainAndKeepsCheckAgainOffered() async {
        let sut = await unconfirmedWithAnAutomaticReadRunning()
        sut.checkAgain()
        store.setScope(scope(identity: 5, manager: managerB))
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        XCTAssertTrue(sut.display.isUsable(.checkAgain))
        sut.checkAgain()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testAScopeChangeDropsAQueuedCheckAgainAndItsAnswer() async {
        let sut = await unconfirmedWithAnAutomaticReadRunning()
        sut.checkAgain()
        store.setScope(scope(identity: 6))
        await settle()
        let before = sectionReader.reads.count
        // The older read's answer arrives first: dropped, and the queued tap with it.
        sectionReader.answer(reading(.none))
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sectionReader.reads.count, before)
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testCheckAgainReadsAnew() async {
        let sut = await opened(.notKnown)
        XCTAssertEqual(sut.display.actions, [.checkAgain])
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

    // MARK: - Actions (AC-02, AC-03, AC-07, AC-09)

    func testPublishGoesStraightToThePINWithThisOpeningsReading() async {
        storeReader.results = [reading(.none), reading(.own)]
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(authorizer.prompts, 1)
        XCTAssertEqual(writer.writes.count, 1)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sut.confirmedChanges, 1)
    }

    func testRemoveConfirmsInPlaceAndCancelWritesNothing() async {
        let sut = await opened(reading(.own))
        sut.tapRemove()
        XCTAssertEqual(sut.display.actions, [.confirmRemove, .cancel])
        XCTAssertEqual(authorizer.prompts, 0)
        sut.cancel()
        XCTAssertEqual(sut.display.actions, [.remove])
        XCTAssertNil(sut.display.outcomeLine)
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testLeavingMyProfileWhileAConfirmationIsShownWritesNothing() async {
        let sut = await opened(reading(.other(ProfileShieldedAddressReaderTests.validShieldedBytes)))
        sut.tapReplace()
        sut.onDisappear()
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(authorizer.prompts, 0)
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
    }

    func testRemoveOfTheOnlyFieldIsNotUsableWithItsReasonBeforeAnyTapAndATapChangesNothing() async {
        let addresses: [ShieldedAddressReading.Address] = [
            .own, .other(ProfileShieldedAddressReaderTests.validShieldedBytes),
        ]
        for address in addresses {
            let sut = await opened(reading(address, otherFields: false))
            XCTAssertTrue(sut.display.detailLines.contains(ProfileShieldedAddressDisplay.Texts.onlyField))
            XCTAssertEqual(sut.display.disabledActions, [.remove])
            let before = sut.display
            sut.handle(.remove)
            sut.tapRemove()
            XCTAssertEqual(sut.display, before, "a tap of a Remove that is not usable changed the section")
            sut.confirm()
            await settle()
        }
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAReadThatFindsAnotherFieldMakesRemoveUsable() async {
        let sut = await opened(reading(.own, otherFields: false))
        XCTAssertEqual(sut.display.disabledActions, [.remove])
        sut.onDisappear()
        sut.onAppear()
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.disabledActions, [])
        XCTAssertFalse(sut.display.detailLines.contains(ProfileShieldedAddressDisplay.Texts.onlyField))
        sut.tapRemove()
        XCTAssertEqual(sut.display.actions, [.confirmRemove, .cancel])
    }

    func testConfirmedRemoveRunsThroughTheStore() async {
        storeReader.results = [reading(.own), reading(.none)]
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        XCTAssertEqual(writer.writes.map(\.update), [.remove])
        XCTAssertEqual(sut.display.kind, .notPublished)
    }

    func testACancelledPINReturnsToTheStateBeforeAndTheNextAttemptConfirmsAgain() async {
        authorizer.error = DWIdentityAuthorizer.AuthError.cancelled
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sut.display.actions, [.remove])
        XCTAssertNil(sut.display.outcomeLine)
        sut.confirm()
        await settle()
        XCTAssertEqual(authorizer.prompts, 1, "a new attempt skipped the confirmation")
    }

    // MARK: - The mark (AC-12)

    func testAnUnconfirmedChangeOffersCheckAgainOnlyAndAFailedReadKeepsIt() async {
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        XCTAssertEqual(sut.display.actions, [.checkAgain])
        sut.checkAgain()
        await settle()
        sectionReader.answer(.notKnown)
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
    }

    func testReopeningEndsTheMarkOnlyWhenTheReadShowsTheTarget() async {
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        sut.onDisappear()

        sut.onAppear()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed, "reopening ended the mark on another state")

        sut.onDisappear()
        sut.onAppear()
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    func testCheckAgainEndsTheMarkOnAnotherState() async {
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        sut.checkAgain()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
        XCTAssertEqual(sut.display.actions, [.publish])
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testTheSectionShowsWritingWhileTheStoreWrites() async {
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.kind, .writing)
        XCTAssertEqual(sut.display.actions, [])
        writer.release()
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
    }

    // MARK: - No write from reading (AC-15)

    func testUnsupportedAndUnavailableOfferNoWrite() async {
        for read in [ProfileShieldedAddressReadResult.unsupported, .notReady, .notKnown] {
            let sut = await opened(read)
            sut.tapPublish()
            sut.tapRemove()
            sut.tapReplace()
            sut.confirm()
            await settle()
        }
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    // MARK: - A scope change while My Profile is open (AC-06, AC-08, AC-14)

    private func scope(identity: UInt8, manager: Manager) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32), network: "1",
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    func testAnotherIdentityWhileOpenDropsTheStepAndReadsTheNewIdentityBeforeAnyAction() async {
        storeReader.results = [reading(.none), reading(.own)]
        let sut = await opened(reading(.own))
        sut.tapRemove()
        store.setScope(scope(identity: 6))
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sut.display.actions, [])
        XCTAssertEqual(sectionReader.reads.last, scope(identity: 6))
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
        sut.tapPublish()
        await settle()
        XCTAssertEqual(writer.writes.map(\.identityId), [Data(repeating: 6, count: 32)])
    }

    func testAnotherIdentityWhileOpenDropsTheOldIdentitysOutcomeLine() async {
        storeReader.results = [reading(.own), reading(.own)]
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "low")
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        XCTAssertNotNil(sut.display.outcomeLine)
        store.setScope(scope(identity: 6))
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertNil(sut.display.outcomeLine)
    }

    func testARefusalWhoseScopeChangedMeanwhileShowsNeitherItsLineNorItsRead() async {
        storeReader.results = [reading(.own), reading(.own)]
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "low")
        var reads = 0
        storeReader.beforeAnswer = { [unowned self] in
            reads += 1
            // The read again after the refusal: the identity changes while it runs.
            if reads == 2 { self.store.setScope(self.scope(identity: 6)) }
        }
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        XCTAssertNil(sut.display.outcomeLine, "identity 5's refusal was shown for identity 6")
        XCTAssertEqual(sut.display.kind, .checking, "identity 5's read was shown for identity 6")
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(sut.display.kind, .notPublished)
        XCTAssertEqual(sectionReader.reads.last, scope(identity: 6))
    }

    func testAnOutcomeLineSurvivesAScopeOnlyNotKnownForAWhileAndEndsWithItsSession() async {
        storeReader.results = [reading(.own), reading(.own)]
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "low")
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        let line = sut.display.outcomeLine
        XCTAssertNotNil(line)
        // A runtime stop and start: the same wallet, network and identity come back.
        store.scopeUnresolved()
        await settle()
        store.setScope(scope())
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.outcomeLine, line, "a scope only not known for a while dropped the outcome line")
        // A wipe ends the session, even with the same scope back.
        store.scopeUnresolved()
        store.endSession(reason: "wipe")
        store.setScope(scope())
        await settle()
        XCTAssertNil(sut.display.outcomeLine, "the old session's outcome line was shown in the new one")
    }

    func testAnOpeningDuringAnotherOpeningsWriteReadsAgainWhenTheWriteEnds() async {
        // The first opening confirms Publish; the write is held.
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let first = await opened(reading(.none))
        first.tapPublish()
        while !writer.isHeld { await Task.yield() }
        first.onDisappear()

        // My Profile opened again while the change is written: a new view model reads the state from before it.
        let second = viewModel()
        second.onAppear()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertEqual(second.display.kind, .writing)
        let readsBefore = sectionReader.reads.count

        writer.release()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsBefore + 1, "the end of the write was not read after")
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(second.display.kind, .published, "the state from before the change was shown as current")
    }

    func testAWaitForASaveStartedAfterAnotherOpeningsWriteReadsNothingMeanwhile() async {
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let first = await opened(reading(.none))
        first.tapPublish()
        while !writer.isHeld { await Task.yield() }
        let second = viewModel()
        second.onAppear()
        await settle()
        sectionReader.answer(reading(.none))
        await settle()
        // Another identity becomes active while its Edit Profile save runs: the opening waits for that save.
        saves.send([Data(repeating: 6, count: 32)])
        store.setScope(scope(identity: 6))
        await settle()
        let readsDuringWait = sectionReader.reads.count
        XCTAssertEqual(second.display.kind, .updatingProfile)
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsDuringWait, "the section read during the wait for a save")
        writer.release()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsDuringWait, "the end of the old write read during the wait")
    }

    func testAMarkAnotherOpeningEndedIsReadAgainNotShownOverTheOldRead() async {
        // This opening's change ends unconfirmed: the mark shows over its read from before the change.
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let first = await opened(reading(.none))
        first.tapPublish()
        await settle()
        XCTAssertEqual(first.display.kind, .unconfirmed)
        // Another opening's read shows the target and ends the mark.
        store.endMark(scope: scope(), read: reading(.own), onCheckAgain: false)
        await settle()
        XCTAssertNotEqual(first.display.kind, .notPublished, "the state from before the change was shown as current")
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(first.display.kind, .published)
    }

    func testAReadInFlightWhenAnotherOpeningsWriteEndsIsReadAgain() async {
        // The first opening's Publish is written; the second opening's read is still in flight when it ends.
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let first = await opened(reading(.none))
        first.tapPublish()
        while !writer.isHeld { await Task.yield() }
        let second = viewModel()
        second.onAppear()
        await settle()
        writer.release()
        await settle()
        // The pre-write answer lands after the write ended.
        sectionReader.answer(reading(.none))
        await settle()
        XCTAssertNotEqual(second.display.kind, .notPublished, "a read from before the write was shown as current")
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(second.display.kind, .published)
    }

    func testAnOwnChangeWhoseSessionEndedReadsAgainInsteadOfShowingTheOldRead() async {
        storeReader.results = [reading(.none)]
        writer.hold = true
        let sut = await opened(reading(.none))
        sut.tapPublish()
        while !writer.isHeld { await Task.yield() }
        // A wipe ends the session; the same wallet, network and identity come back.
        store.scopeUnresolved()
        store.endSession(reason: "wipe")
        store.setScope(scope())
        await settle()
        writer.release()
        await settle()
        XCTAssertNotEqual(sut.display.kind, .notPublished, "the state from before the change was shown as current")
        let pending = sectionReader.pending
        XCTAssertGreaterThan(pending, 0, "the scope was not read again")
    }

    func testAChangeStoppedByASessionEndDuringItsPINReadsAgain() async {
        let sut = await opened(reading(.none))
        authorizer.duringPrompt = { [unowned self] in
            self.store.scopeUnresolved()
            self.store.endSession(reason: "wipe")
            self.store.setScope(self.scope())
        }
        let readsBefore = sectionReader.reads.count
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sectionReader.reads.count, readsBefore + 1, "the read from before the session end stayed current")
        XCTAssertTrue(writer.writes.isEmpty)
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

    func testAReReadDropsTheInPlaceStepShownOverTheOldRead() async {
        let sut = await opened(reading(.own))
        sut.tapRemove()
        XCTAssertEqual(sut.display.actions, [.confirmRemove, .cancel])
        // Another opening's change makes the read stale: the section reads again.
        store.endSession(reason: "test")
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.actions, [.remove], "the step drawn for the old read was shown over the new one")
    }

    func testAChangeWrittenForAClosedOpeningStillMakesTheNewOpeningReadTheCredits() async {
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        let first = await opened(reading(.none))
        first.tapPublish()
        while !writer.isHeld { await Task.yield() }
        first.onDisappear()
        let second = viewModel()
        second.onAppear()
        await settle()
        writer.release()
        await settle()
        XCTAssertEqual(second.confirmedChanges, 1, "the new opening's sheet does not read the paid credits again")
    }

    func testTheOpeningThatRanTheChangeDoesNotReadAgainAfterItsOwnWrite() async {
        storeReader.results = [reading(.none), reading(.own)]
        let sut = await opened(reading(.none))
        let readsBefore = sectionReader.reads.count
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sectionReader.reads.count, readsBefore, "the store's read back was read again")
    }

    // MARK: - One opening (R6)

    func testASecondAppearanceWhileOpenRestartsNothing() async {
        storeReader.results = [reading(.own), reading(.own)]
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), "low")
        let sut = await opened(reading(.own))
        sut.tapRemove()
        sut.confirm()
        await settle()
        let line = sut.display.outcomeLine
        XCTAssertNotNil(line)
        let readsBefore = sectionReader.reads.count
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.outcomeLine, line, "a second appearance dropped the outcome line")
        XCTAssertEqual(sectionReader.reads.count, readsBefore, "a second appearance started a read")
    }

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
        XCTAssertEqual(sut.display.actions, [])
    }

    func testAReplacedManagerReadsAgainWithTheNewManagerAndDropsTheStep() async {
        let sut = await opened(reading(.own))
        sut.tapRemove()
        let replacement = Manager()
        store.setScope(scope(identity: 5, manager: replacement))
        await settle()
        XCTAssertEqual(sectionReader.reads.last, scope(identity: 5, manager: replacement))
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.actions, [.remove])
    }

    // MARK: - Never left in «Checking…» without a read (AC-06)

    func testAnExecutionThatBringsNoReadKeepsTheReadOfTheNewScope() async {
        storeReader.results = [reading(.none)]
        writer.hold = true
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertTrue(writer.isHeld)
        // The session ends while the change is written; the section reads the new identity.
        store.setScope(scope(identity: 6))
        await settle()
        writer.release()
        await settle()
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published, "the section stayed in «Checking…» with no read in flight")
    }

    // MARK: - While a change starts (OD-51)

    func testDuringThePINAndTheFreshReadTheSectionShowsProgressAndNoAction() async {
        storeReader.results = [reading(.none), reading(.own)]
        let sut = await opened(reading(.none))
        var duringPrompt: ProfileShieldedAddressDisplayState?
        authorizer.duringPrompt = { duringPrompt = sut.display }
        sut.tapPublish()
        await settle()
        XCTAssertEqual(duringPrompt?.kind, .notPublished)
        XCTAssertEqual(duringPrompt?.actions, [])
        XCTAssertEqual(duringPrompt?.showsProgress, true)
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sut.display.actions, [.remove])
    }

    func testACancelledPINShowsTheActionsAgain() async {
        authorizer.error = DWIdentityAuthorizer.AuthError.cancelled
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertFalse(sut.display.showsProgress)
        XCTAssertEqual(sut.display.actions, [.publish])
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
        XCTAssertEqual(sut.display.actions, [])
        XCTAssertTrue(sectionReader.reads.isEmpty, "the section read while the save was being written")

        saves.send([])
        await settle()
        XCTAssertEqual(sut.display.kind, .checking)
        XCTAssertEqual(sectionReader.reads, [scope()])
        sectionReader.answer(reading(.own))
        await settle()
        XCTAssertEqual(sut.display.kind, .published)
        XCTAssertEqual(sut.display.actions, [.remove])
        XCTAssertTrue(sut.display.isUsable(.remove), "a display name just saved did not make Remove usable")
        XCTAssertEqual(sectionReader.reads.count, 1)
    }

    func testTheWaitEndsWithNotKnownAfter30SecondsAndCheckAgainReadsDuringTheSave() async {
        let sut = await openedDuringASave()
        XCTAssertEqual(clock.sleeps, [30], "the wait's limit is not the read's 30 seconds")
        XCTAssertEqual(sut.display.kind, .updatingProfile)
        clock.pass(30)
        await settle()
        XCTAssertEqual(sut.display.kind, .notKnown)
        XCTAssertEqual(sut.display.actions, [.checkAgain])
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
        let auto = Section.ReadPhase.reading(kind: .automatic, queuedTap: false)
        let check = Section.ReadPhase.reading(kind: .checkAgain, queuedTap: false)
        func decide(_ cause: Section.ReadCause, _ phase: Section.ReadPhase, _ budget: Section.SaveWaitBudget,
                    saves: Bool = true, idle: Bool = true) -> Section.ReadDecision {
            Section.decide(cause, phase: phase, budget: budget, saveHolds: saves, storeIdle: idle)
        }
        // Taps: a read of their own after any wait; queued on an automatic read; ignored on a Check again read.
        XCTAssertEqual(decide(.checkAgain, .idle, .left(10)), .read(.checkAgain))
        XCTAssertEqual(decide(.checkAgain, .waiting(id: 1), .left(10)), .read(.checkAgain))
        XCTAssertEqual(decide(.checkAgain, auto, .spent), .queueTap)
        XCTAssertEqual(decide(.checkAgain, check, .spent), .ignore)
        // Automatic causes wait only with the store idle, a save holding the scope and budget left.
        for cause in [Section.ReadCause.opening, .scopeChanged, .tick, .stale, .executionEnd] {
            XCTAssertEqual(decide(cause, .idle, .unset), .wait(ProfileShieldedAddressReader.timeLimit), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7)), .wait(7), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .spent), .read(.automatic), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7), saves: false), .read(.automatic), "\(cause)")
            XCTAssertEqual(decide(cause, .idle, .left(7), idle: false), .read(.automatic), "\(cause)")
        }
        // A restart replaces what runs; the other automatic causes leave a wait or a read alone.
        for phase in [Section.ReadPhase.waiting(id: 1), auto, check] {
            XCTAssertEqual(decide(.scopeChanged, phase, .spent), .read(.automatic))
            for cause in [Section.ReadCause.tick, .stale, .executionEnd] {
                XCTAssertEqual(decide(cause, phase, .spent), .ignore, "\(cause) \(phase)")
            }
        }
        // A save's end reads only for a live wait.
        XCTAssertEqual(decide(.saveEnded, .waiting(id: 1), .left(3), saves: false), .read(.automatic))
        XCTAssertEqual(decide(.saveEnded, .idle, .spent, saves: false), .ignore)
        XCTAssertEqual(decide(.saveEnded, auto, .spent, saves: false), .ignore)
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
        XCTAssertEqual(sut.display.actions, [])
        XCTAssertTrue(sectionReader.reads.isEmpty)
    }

    // T28: the wait lasts at most 30 s even when a write that started before it ends during it.
    func testAWriteEndingDuringTheWaitKeepsTheWaitsTimeLimit() async {
        storeReader.results = [reading(.none), reading(.own), reading(.none)]
        let sut = await opened(reading(.none))
        writer.hold = true
        sut.tapPublish()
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

    /// Another opening's change of the store that leaves it idle: the shown read is stale.
    private func anotherOpeningChangedTheStore() {
        store.setUnconfirmed(scope: scope(), target: .own)
        store.endMark(scope: scope(), read: reading(.own), onCheckAgain: false)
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

    func testNoWaitWhileAChangeIsNotConfirmed() async {
        storeReader.results = [reading(.none)]
        writer.error = PlatformWalletError.unknown("connection lost")
        let sut = await opened(reading(.none))
        sut.tapPublish()
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        sut.onDisappear()

        saves.send([scope().identityId])
        sut.onAppear()
        await settle()
        XCTAssertEqual(sut.display.kind, .unconfirmed)
        XCTAssertEqual(sectionReader.reads.count, 2, "«sent, not confirmed» waited for the save")
    }

    // MARK: - An automatic write being waited for

    /// Starts an automatic publish of the scope that is held in its write, then opens the section.
    private func openedDuringAnAutomaticWrite() async -> ProfileShieldedAddressSectionViewModel {
        store.setScope(scope())
        storeReader.results = [reading(.none), reading(.own)]
        writer.hold = true
        Task { _ = await store.executeAutomatic(scope: scope(), admit: { nil }) }
        await settle()
        XCTAssertTrue(writer.isHeld, "the automatic write did not start")
        let sut = viewModel()
        sut.onAppear()
        await settle()
        return sut
    }

    func testAnOpeningDuringAnAutomaticWriteSaysUpdatingAndReadsOnlyOnceTheWriteEnds() async {
        let sut = await openedDuringAnAutomaticWrite()
        XCTAssertEqual(sut.display.kind, .updatingProfile, "an automatic write was shown as the holder's own change")
        XCTAssertEqual(sut.display.status, "Updating the profile…")
        XCTAssertTrue(sut.display.showsProgress)
        XCTAssertEqual(sut.display.actions, [])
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
        XCTAssertEqual(sut.display.actions, [.checkAgain])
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
        XCTAssertNotEqual(sut.display.kind, .unconfirmed)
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
        XCTAssertFalse(store.isProfileOpen)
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
}
