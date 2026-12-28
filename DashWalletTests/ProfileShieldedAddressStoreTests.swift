import Combine
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ProfileShieldedAddressStoreTests: XCTestCase {
    private struct FakeFailure: Error {}

    @MainActor
    final class FakeReader: ProfileShieldedAddressStateReading {
        var results: [ProfileShieldedAddressReadResult] = []
        var fallback: ProfileShieldedAddressReadResult = .notKnown
        var defaultAddressValue: Data? = Data(repeating: 1, count: 43)
        /// Runs before a read answers, e.g. to switch the scope while it runs.
        var beforeAnswer: (() -> Void)?
        private(set) var reads: [IdentityShieldedScope] = []

        func read(scope: IdentityShieldedScope) async -> ProfileShieldedAddressReadResult {
            reads.append(scope)
            beforeAnswer?()
            return results.isEmpty ? fallback : results.removeFirst()
        }

        func readStamped(scope: IdentityShieldedScope) async
            -> (result: ProfileShieldedAddressReadResult, ticket: ProfileShieldedAddressPublishRecord.Ticket?) {
            (await read(scope: scope), nil)
        }

        func defaultAddress(scope: IdentityShieldedScope) -> Data? { defaultAddressValue }

        private(set) var writesEnded: [IdentityShieldedScope] = []
        /// How many reads had started when each write ended: the read back must start after it.
        private(set) var readsAtWriteEnd: [Int] = []
        func profileWriteEnded(scope: IdentityShieldedScope) {
            writesEnded.append(scope)
            readsAtWriteEnd.append(reads.count)
        }
    }

    /// The PIN check the profile coordinator's own saves ask; shared with its tests.
    @MainActor
    final class FakeAuthorizer: ProfileShieldedAddressAuthorizing {
        var error: Error?
        /// Runs while the PIN prompt is up, e.g. to switch the identity.
        var duringPrompt: (() -> Void)?
        private(set) var prompts = 0

        func authorize() async throws {
            prompts += 1
            duringPrompt?()
            if let error { throw error }
        }
    }

    /// Records every shielded write; can hold one until released and fail with a set error.
    @MainActor
    final class RecordingWriter: DWShieldedAddressProfileWriting {
        struct Write: Equatable {
            let update: DashPayPaymentAddressUpdate
            let identityId: Data
            let profileExists: Bool
        }

        var error: Error?
        var hold = false

        private(set) var writes: [Write] = []
        private var held: CheckedContinuation<Void, Never>?

        var isHeld: Bool { held != nil }

        /// Another profile write (an Edit Profile save) holds the slot.
        var slotBusy = false
        /// The slot the store holds now; nil when free.
        private(set) var slot: ProfileWriteReservation?
        private var nextSlot: UInt64 = 0

        func reserveShieldedAddressWrite(target: ProfileWriteTarget) -> ProfileWriteReservation? {
            guard !slotBusy, slot == nil else { return nil }
            nextSlot += 1
            slot = ProfileWriteReservation(id: nextSlot, kind: .shieldedAddress, target: target)
            return slot
        }

        func release(_ reservation: ProfileWriteReservation) {
            if slot == reservation { slot = nil }
        }

        func writeShieldedAddress(_ address: DashPayPaymentAddressUpdate, reservation: ProfileWriteReservation,
                                  profileExists: Bool) async throws -> DashPayProfile {
            writes.append(Write(update: address, identityId: reservation.target.identityId,
                                profileExists: profileExists))
            if hold { await withCheckedContinuation { held = $0 } }
            if let error { throw error }
            return DashPayProfile(shieldedAddress: Data(repeating: 1, count: 43))
        }

        func release() {
            held?.resume()
            held = nil
        }
    }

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

        func readStamped(scope: IdentityShieldedScope) async
            -> (result: ProfileShieldedAddressReadResult, ticket: ProfileShieldedAddressPublishRecord.Ticket?) {
            (await read(scope: scope), nil)
        }

        func defaultAddress(scope: IdentityShieldedScope) -> Data? { Data(repeating: 1, count: 43) }

        func profileWriteEnded(scope: IdentityShieldedScope) {}

        func answer(_ result: ProfileShieldedAddressReadResult) {
            guard !waiting.isEmpty else { return }
            waiting.removeFirst().resume(returning: result)
        }
    }

    private final class Manager {}

    private let managerA = Manager()
    private let managerB = Manager()

    private func scope(wallet: UInt8 = 1, network: String = "1", identity: UInt8 = 5, manager: AnyObject? = nil)
        -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: wallet, count: 32), network: network,
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager ?? managerA))
    }

    private let other = Data(repeating: 8, count: 43)

    private func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true) -> ShieldedAddressReading {
        ShieldedAddressReading(address: address, profileExists: profile)
    }

    private let reader = FakeReader()
    private let writer = RecordingWriter()
    private lazy var store = ProfileShieldedAddressStore(reader: reader, writer: writer)

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func rejection(_ code: UInt32) -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded by Platform")
    }

    // MARK: - Session scope and the write in flight

    func testTheScopeEpochMovesOnEveryUnequalScopeAndEndedSessionButNotOnAnEqualOne() {
        let a = scope(identity: 5)
        var epoch = store.scopeEpoch
        func moved(_ change: () -> Void, _ expected: Bool, _ name: String) {
            change()
            XCTAssertEqual(store.scopeEpoch != epoch, expected, name)
            epoch = store.scopeEpoch
        }
        moved({ store.setScope(a) }, true, "a scope")
        moved({ store.setScope(a) }, false, "the equal scope again")
        moved({ store.setScope(scope(identity: 5, manager: managerB)) }, true, "another manager, same key")
        moved({ store.scopeUnresolved() }, true, "unresolved")
        moved({ store.setScope(a) }, true, "back")
        moved({ store.endSession(reason: "wipe") }, true, "an ended session")
    }

    func testAScopeChangeStopsShowingARunningWrite() {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: a))
        XCTAssertEqual(store.state(for: a), .writing)
        XCTAssertEqual(store.state(for: scope(identity: 6)), .idle, "another identity's write was shown")
        store.setScope(scope(identity: 6))
        XCTAssertEqual(store.state, .idle)
    }

    func testOnlyOneWriteIsHeldAtATime() {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: a))
        XCTAssertFalse(store.beginWriting(scope: scope(identity: 6)))
        XCTAssertEqual(store.state, .writing(ProfileShieldedAddressScopeKey(a)))
    }

    // MARK: - Not sent: an error before anything was signed (OD-37)

    func testAnErrorRaisedBeforeSigningIsNotSent() async {
        let cases: [(Error, ProfileShieldedAddressAutomaticOutcome)] = [
            (DWProfileUpdateCoordinator.CoordinatorError.noWallet, .notSent(.scopeChanged)),
            (DWProfileUpdateCoordinator.CoordinatorError.noModelContainer, .notSent(.scopeChanged)),
            (DWProfileUpdateCoordinator.CoordinatorError.noIdentity, .notSent(.scopeChanged)),
            (DWProfileUpdateCoordinator.CoordinatorError.targetChanged, .notSent(.scopeChanged)),
            (DWProfileUpdateCoordinator.CoordinatorError.writeInFlight, .notSent(.anotherWriteInFlight)),
            (DWProfileUpdateCoordinator.CoordinatorError.profileWrite(PlatformWalletError.unknown("lost")),
             .notConfirmed),
        ]
        for (error, expected) in cases {
            let a = scope()
            store.setScope(a)
            writer.error = error
            reader.results = [.reading(reading(.none))]
            let outcome = await automatic(a)
            XCTAssertEqual(outcome, expected, "\(error)")
            XCTAssertEqual(store.state, .idle, "\(error)")
        }
    }

    func testAnSDKFailureClassedAsNeverSentIsNotDelivered() async {
        let a = scope()
        store.setScope(a)
        writer.error = PlatformWalletError.walletOperation(
            "no usable key", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        reader.results = [.reading(reading(.none))]
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notSent(.notDelivered))
        XCTAssertEqual(store.state, .idle)
        // A failure classed as maybe sent or holding a lock, or not classed at all, stays «not confirmed».
        let lock = AssetLockBuiltOutPoint(rawBytes: Data(repeating: 5, count: 36))
        for payment in [PlatformPaymentClass(delivery: .maybeSent, isRetryable: false),
                        lock.map { PlatformPaymentClass(delivery: .lockHeld($0), isRetryable: false) }, nil] {
            writer.error = PlatformWalletError.walletOperation("lost", payment: payment)
            reader.results = [.reading(reading(.none))]
            let unknown = await automatic(a)
            XCTAssertEqual(unknown, .notConfirmed, "\(String(describing: payment))")
        }
    }

    func testTheWalletsOwnCreditsCheckIsTheCreditsRefusalAndAMaybeSentClassWinsOverAConsensusCode() async {
        let a = scope()
        let lock = AssetLockBuiltOutPoint(rawBytes: Data(repeating: 5, count: 36))
        func coded(_ code: UInt32, _ payment: PlatformPaymentClass?) -> Error {
            PlatformWalletError.consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded",
                                                   payment: payment)
        }
        let maybe = PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        var cases: [(Error, ProfileShieldedAddressAutomaticOutcome)] = [
            (PlatformWalletError.insufficientIdentityCredits(
                identityId: "id", required: 10, available: 1, payment: notSent), .refusedCredits),
            (rejection(PlatformConsensusCode.duplicateUniqueIndex), .refused),
            (coded(PlatformConsensusCode.duplicateUniqueIndex, notSent), .refused),
            (coded(PlatformConsensusCode.identityInsufficientBalance, notSent), .refusedCredits),
            // A write Rust says may have been sent is never refused, whatever code it carries.
            (coded(PlatformConsensusCode.duplicateUniqueIndex, maybe), .notConfirmed),
            (coded(PlatformConsensusCode.identityInsufficientBalance, maybe), .notConfirmed),
        ]
        if let lock {
            cases.append((coded(PlatformConsensusCode.duplicateUniqueIndex,
                                PlatformPaymentClass(delivery: .lockHeld(lock), isRetryable: false)), .notConfirmed))
        }
        store.setScope(a)
        for (error, expected) in cases {
            writer.error = error
            reader.results = [.reading(reading(.none))]
            let outcome = await automatic(a)
            XCTAssertEqual(outcome, expected, "\(error)")
        }
    }

    // MARK: - The session of a write

    func testEndingASessionWhileIdleStillEndsIt() {
        store.setScope(scope())
        let before = store.sessionId
        store.endSession(reason: "test")
        XCTAssertNotEqual(store.sessionId, before)
        store.scopeUnresolved()
        store.setScope(scope())
        XCTAssertNotEqual(store.sessionId, before)
    }

    func testAnUnresolvedScopeOrAReplacedManagerKeepsTheSession() {
        store.setScope(scope(manager: managerA))
        let session = store.sessionId
        store.scopeUnresolved()
        store.setScope(scope(manager: managerB))
        XCTAssertEqual(store.sessionId, session)
        store.setScope(scope(identity: 6))
        XCTAssertNotEqual(store.sessionId, session)
    }

    // MARK: - The change count a read is current for

    func testEveryChangeOfTheWriteAndEverySessionEndIsCounted() async {
        let a = scope()
        store.setScope(a)
        var counts = [store.changeCount]
        XCTAssertTrue(store.beginWriting(scope: a))
        counts.append(store.changeCount)
        reader.results = [.reading(reading(.none))]
        writer.error = rejection(PlatformConsensusCode.duplicateUniqueIndex)
        store.endSession(reason: "test")
        counts.append(store.changeCount)
        store.setScope(a)
        _ = await automatic(a)
        counts.append(store.changeCount)
        store.endSession(reason: "test")
        counts.append(store.changeCount)
        XCTAssertEqual(Set(counts).count, counts.count, "a change was not counted: \(counts)")
    }

    func testEveryWrittenChangeIsCountedEvenWhenItsSessionEnded() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        _ = await automatic(a)
        XCTAssertEqual(store.writtenChanges, 1)
        writer.hold = true
        reader.results = [.reading(reading(.none))]
        let running = Task { await self.automatic(a) }
        while !writer.isHeld { await Task.yield() }
        store.endSession(reason: "test")
        writer.release()
        _ = await running.value
        XCTAssertEqual(store.writtenChanges, 2, "a paid write was not counted")
        writer.hold = false
        store.setScope(a)
        // After a write that is not confirmed, or a refusal (for credits too), the credits are worth reading again.
        for error in [PlatformWalletError.unknown("connection lost") as Error,
                      rejection(PlatformConsensusCode.identityInsufficientBalance)] {
            writer.error = error
            reader.results = [.reading(reading(.none))]
            _ = await automatic(a)
        }
        XCTAssertEqual(store.writtenChanges, 4, "the credits were not read again after a write that may have cost them")
        // A write the wallet stopped for another reason than credits changed nothing they show.
        writer.error = PlatformWalletError.walletOperation(
            "no key", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        reader.results = [.reading(reading(.none))]
        _ = await automatic(a)
        XCTAssertEqual(store.writtenChanges, 4, "the credits were read again after a write that changed nothing")
    }

    func testTheStoresScopeIsPublishedToItsObservers() {
        var seen: [IdentityShieldedScope?] = []
        let subscription = store.$scope.sink { seen.append($0) }
        store.setScope(scope(identity: 5))
        store.setScope(nil)
        XCTAssertEqual(seen, [nil, scope(identity: 5), nil])
        withExtendedLifetime(subscription) {}
    }

    // MARK: - The automatic write

    /// The admission the store is given; a test sets it to stand for the device's mark.
    private var admission: ProfileShieldedAutomaticAdmission.Stop?

    private func automatic(_ scope: IdentityShieldedScope) async -> ProfileShieldedAddressAutomaticOutcome {
        await store.executeAutomatic(scope: scope) { [unowned self] in
            let state = self.store.state(for: scope)
            return self.admission ?? ProfileShieldedAutomaticAdmission.stop(isMarked: false, storeState: state)
        }
    }

    func testAnAutomaticWriteSetsOnlyTheOwnDefaultAddressWithNoPINAndReadsBack() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .published)
        XCTAssertEqual(writer.writes, [RecordingWriter.Write(update: .set(Data(repeating: 1, count: 43)),
                                                             identityId: a.identityId, profileExists: true)])
        XCTAssertEqual(reader.reads.count, 2, "a fresh read before the write and a read back after it")
        XCTAssertEqual(store.state, .idle)
    }

    func testAnAutomaticWriteWithNoProfileCreatesOneHoldingOnlyTheAddress() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none, profile: false)), .reading(reading(.own))]
        _ = await automatic(a)
        XCTAssertEqual(writer.writes.map(\.profileExists), [false])
    }

    func testTheStoreHoldsAnAutomaticWritingStateWhileTheWriteRuns() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        writer.hold = true
        let run = Task { await self.automatic(a) }
        await settle()
        XCTAssertTrue(writer.isHeld)
        XCTAssertEqual(store.state, .writing(ProfileShieldedAddressScopeKey(a)))
        XCTAssertEqual(store.state(for: a), .writing)
        writer.release()
        _ = await run.value
        XCTAssertEqual(store.state, .idle)
    }

    func testAFreshReadThatShowsTheOwnOrAnotherAddressWritesNothing() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.own))]
        let own = await automatic(a)
        reader.results = [.reading(reading(.other(other)))]
        let another = await automatic(a)
        XCTAssertEqual(own, .alreadyPublished)
        XCTAssertEqual(another, .anotherAddress)
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(store.state, .idle)
    }

    func testAReadThatProvesNothingWritesNothing() async {
        let a = scope()
        store.setScope(a)
        let cases: [(ProfileShieldedAddressReadResult, ProfileShieldedAutomaticNotSentReason)] = [
            (.notKnown, .readFailed), (.unsupported, .unsupported), (.notReady, .notReady),
        ]
        for (read, reason) in cases {
            reader.results = [read]
            let outcome = await automatic(a)
            XCTAssertEqual(outcome, .notSent(reason))
        }
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testNoDefaultAddressAfterTheReadWritesNothing() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        reader.defaultAddressValue = nil
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notSent(.notReady))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAnotherScopeOrAScopeChangedDuringTheReadWritesNothing() async {
        let a = scope()
        store.setScope(scope(identity: 6))
        let stale = await automatic(a)
        XCTAssertEqual(stale, .notSent(.scopeChanged))

        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        reader.beforeAnswer = { [unowned self] in self.store.setScope(self.scope(identity: 6)) }
        let switched = await automatic(a)
        XCTAssertEqual(switched, .notSent(.scopeChanged))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testTheDevicesMarkRecordedDuringTheFreshReadWritesNothing() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        reader.beforeAnswer = { [unowned self] in self.admission = .marked }
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notSent(.marked))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAFieldThatIsNotAnAddressOfTheNetworkIsNeverReplaced() async {
        let a = scope()
        store.setScope(a)
        var unreadable = reading(.none)
        unreadable.holdsUnreadableAddress = true
        reader.results = [.reading(unreadable)]
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .anotherAddress)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAnAutomaticWriteIsRefusedWhileAnotherWriteIsHeld() async {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: scope(identity: 6)))
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notSent(.writing))
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testTheCoordinatorsGateTakenIsNotSent() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        writer.error = DWProfileUpdateCoordinator.CoordinatorError.writeInFlight
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notSent(.anotherWriteInFlight))
        XCTAssertEqual(store.state, .idle)
    }

    func testCertainRefusalsAreTold() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        writer.error = rejection(PlatformConsensusCode.identityInsufficientBalance)
        let credits = await automatic(a)
        reader.results = [.reading(reading(.none))]
        writer.error = rejection(PlatformConsensusCode.duplicateUniqueIndex)
        let other = await automatic(a)
        XCTAssertEqual(credits, .refusedCredits)
        XCTAssertEqual(other, .refused)
        XCTAssertEqual(store.state, .idle)
    }

    func testTheWriteSlotIsFreedOnEveryExitOfTheAutomaticWrite() async {
        let a = scope()
        store.setScope(a)
        let cases: [(Error?, ProfileShieldedAddressReadResult?)] = [
            (nil, .reading(reading(.own))), (PlatformWalletError.unknown("lost"), nil),
            (rejection(PlatformConsensusCode.identityInsufficientBalance), nil),
            (PlatformWalletError.walletOperation("no key",
                                                payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)),
             nil),
        ]
        for (error, back) in cases {
            writer.error = error
            reader.results = [.reading(reading(.none))] + (back.map { [$0] } ?? [])
            _ = await automatic(a)
            XCTAssertNil(writer.slot, "\(String(describing: error)): the slot was kept")
        }
        // A write whose session ended while it ran frees the slot too.
        writer.error = nil
        writer.hold = true
        reader.results = [.reading(reading(.none))]
        let run = Task { await self.automatic(a) }
        while !writer.isHeld { await Task.yield() }
        XCTAssertNotNil(writer.slot)
        store.endSession(reason: "test")
        writer.release()
        _ = await run.value
        XCTAssertNil(writer.slot, "a write whose session ended kept the slot")
    }

    func testTheDecidedScopeTellsNoIdentityFromAScopeNotKnownForAWhile() {
        XCTAssertEqual(store.decidedScope, .notYet)
        let a = scope()
        store.setScope(a)
        XCTAssertEqual(store.decidedScope, .identity(ProfileShieldedAddressScopeKey(a)))
        store.scopeUnresolved()
        XCTAssertEqual(store.decidedScope, .identity(ProfileShieldedAddressScopeKey(a)), "a scope not known keeps it")
        store.setScope(nil)
        XCTAssertEqual(store.decidedScope, .noIdentity)
    }

    func testACreateThatMeetsAProfileItDidNotReadIsTheRunsRefusedWrite() async {
        // A read that did not show the profile Edit Profile's first save just created: the create is refused as a
        // duplicate. Platform charged it, so it is the run's one write, refused (AC-07, AC-11).
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none, profile: false))]
        writer.error = rejection(PlatformConsensusCode.duplicateUniqueIndex)
        let changes = store.writtenChanges
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .refused, "a charged refusal was reported as not sent")
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(store.writtenChanges, changes &+ 1, "the credits are read again after a charged write")
    }

    func testACreateThatMeetsADuplicateButMayHaveBeenSentStaysNotConfirmed() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none, profile: false))]
        writer.error = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.duplicateUniqueIndex, kind: .state), "reworded",
            payment: PlatformPaymentClass(delivery: .maybeSent, isRetryable: false))
        let outcome = await automatic(a)
        XCTAssertEqual(outcome, .notConfirmed, "a write that may have landed was reported as not sent")
    }

    func testOnlyAWriteThatMayHaveChangedTheProfileFencesTheReadingsItCrossed() async {
        // Automatic path: written and not confirmed end a write; a refusal changed nothing.
        let a = scope()
        store.setScope(a)
        let cases: [(Error?, Bool)] = [(nil, true), (FakeFailure(), true),
                                       (rejection(PlatformConsensusCode.duplicateUniqueIndex), false),
                                       (rejection(PlatformConsensusCode.identityInsufficientBalance), false)]
        for (error, ended) in cases {
            let before = reader.writesEnded.count
            let readsBefore = reader.reads.count
            reader.results = [.reading(reading(.none)), .reading(reading(.own))]
            writer.error = error
            _ = await automatic(a)
            XCTAssertEqual(reader.writesEnded.count - before, ended ? 1 : 0, "\(String(describing: error))")
            if ended {
                XCTAssertEqual(reader.readsAtWriteEnd.last, readsBefore + 1,
                               "the write ended after the read back started, so the read back was fenced")
            }
        }
    }

    func testAnUnknownErrorOrAReadBackWithoutTheAddressIsNotConfirmedWithoutTheMark() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        writer.error = FakeFailure()
        let failed = await automatic(a)
        XCTAssertEqual(failed, .notConfirmed)
        XCTAssertEqual(store.state, .idle)

        writer.error = nil
        for back in [ProfileShieldedAddressReadResult.reading(reading(.none)), .notKnown] {
            reader.results = [.reading(reading(.none)), back]
            let outcome = await automatic(a)
            XCTAssertEqual(outcome, .notConfirmed)
            XCTAssertEqual(store.state, .idle)
            XCTAssertEqual(store.state(for: a), .idle)
        }
    }

    func testAnAutomaticWriteWhoseSessionEndedIsNotShown() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        writer.hold = true
        let run = Task { await self.automatic(a) }
        await settle()
        store.setScope(scope(identity: 6))
        writer.release()
        let outcome = await run.value
        XCTAssertEqual(outcome, .notConfirmed)
        XCTAssertEqual(store.state, .idle)
    }
}
