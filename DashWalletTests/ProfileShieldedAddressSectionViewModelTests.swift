import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ShieldedAddressSectionViewModelTests: XCTestCase {
    typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter

    /// A reader whose reads wait until the test answers them, in order.
    @MainActor
    final class HeldReader: ProfileShieldedAddressStateReading {
        private(set) var reads: [IdentityShieldedScope] = []
        private var waiting: [CheckedContinuation<ProfileShieldedAddressReadResult, Never>] = []

        var pending: Int { waiting.count }

        func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult {
            reads.append(scope)
            return await withCheckedContinuation { waiting.append($0) }
        }

        func defaultAddress(scope: IdentityShieldedScope) -> Data? { Data(repeating: 1, count: 43) }

        func supportsShieldedAddress(scope: IdentityShieldedScope) async -> Bool? { true }

        func answer(_ result: ProfileShieldedAddressReadResult) {
            guard !waiting.isEmpty else { return }
            waiting.removeFirst().resume(returning: result)
        }
    }

    private final class Manager {}

    private let manager = Manager()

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

    // MARK: - Open and close reported to the store (spec AC-10)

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

    // MARK: - An automatic write being waited for (spec AC-10)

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
