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

        func defaultAddress(scope: IdentityShieldedScope) -> Data? { defaultAddressValue }

        /// The support answer; nil when the check fails or does not finish.
        var supportValue: Bool? = true
        /// Runs before the support check answers, e.g. to switch the scope while it runs.
        var beforeSupport: (() -> Void)?

        func supportsShieldedAddress(scope: IdentityShieldedScope) async -> Bool? {
            beforeSupport?()
            return supportValue
        }
    }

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

        func writeShieldedAddress(_ address: DashPayPaymentAddressUpdate, identityId: Identifier,
                                  profileExists: Bool) async throws -> DashPayProfile {
            writes.append(Write(update: address, identityId: identityId, profileExists: profileExists))
            if hold { await withCheckedContinuation { held = $0 } }
            if let error { throw error }
            return DashPayProfile(shieldedAddress: Data(repeating: 1, count: 43))
        }

        func release() {
            held?.resume()
            held = nil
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

    private func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true,
                         otherFields: Bool = true) -> ShieldedAddressReading {
        ShieldedAddressReading(address: address, profileExists: profile, hasOtherFields: otherFields)
    }

    private let reader = FakeReader()
    private let authorizer = FakeAuthorizer()
    private let writer = RecordingWriter()
    private lazy var store = ProfileShieldedAddressStore(reader: reader, authorizer: authorizer, writer: writer)

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func rejection(_ code: UInt32) -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded by Platform")
    }

    // MARK: - T7: session scope, the mark and the entry

    func testTheMarkBelongsToItsScopeAndIsNeverShownForAnother() {
        let a = scope(identity: 5)
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        XCTAssertEqual(store.state(for: a), .unconfirmed(target: .own))
        XCTAssertEqual(store.state(for: scope(identity: 6)), .idle)
        XCTAssertEqual(store.state(for: scope(wallet: 2)), .idle)
        XCTAssertEqual(store.state(for: scope(network: "0")), .idle)
    }

    func testSwitchingToAnotherIdentityAndBackDropsTheMark() {
        let a = scope(identity: 5)
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        store.setScope(scope(identity: 6))
        store.setScope(a)
        XCTAssertEqual(store.state(for: a), .idle)
        XCTAssertEqual(store.state, .idle)
    }

    func testANetworkSwitchOrAnotherWalletDropsTheMark() {
        for next in [scope(network: "0"), scope(wallet: 2)] {
            let a = scope()
            store.setScope(a)
            store.setUnconfirmed(scope: a, target: ShieldedAddressReading.Address.none)
            store.setScope(next)
            XCTAssertEqual(store.state, .idle)
        }
    }

    func testAWipeDropsTheMarkAndWritesNothing() {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        store.setScope(nil)
        XCTAssertEqual(store.state, .idle)
        XCTAssertNil(store.scope)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAReplacedManagerKeepsTheMark() {
        let a = scope(manager: managerA)
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        let b = scope(manager: managerB)
        store.setScope(b)
        XCTAssertEqual(store.state(for: b), .unconfirmed(target: .own))
        XCTAssertEqual(store.scope, b)
    }

    func testAScopeChangeStopsShowingARunningWrite() {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: a, kind: .holder(.publish)))
        XCTAssertEqual(store.state(for: a), .writing(.holder(.publish)))
        store.setScope(scope(identity: 6))
        XCTAssertEqual(store.state, .idle)
    }

    func testOnlyOneWriteIsHeldAtATime() {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: a, kind: .holder(.publish)))
        XCTAssertFalse(store.beginWriting(scope: a, kind: .holder(.remove)))
        XCTAssertEqual(store.state, .writing(ProfileShieldedAddressScopeKey(a), .holder(.publish)))
    }

    func testAReadShowingTheTargetEndsTheMark() {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        store.endMark(scope: a, read: .reading(reading(.own)), onCheckAgain: false)
        XCTAssertEqual(store.state, .idle)
    }

    func testAnotherStateEndsTheMarkOnlyOnCheckAgain() {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        store.endMark(scope: a, read: .reading(reading(.none)), onCheckAgain: false)
        XCTAssertEqual(store.state(for: a), .unconfirmed(target: .own), "reopening ended the mark on another state")
        store.endMark(scope: a, read: .reading(reading(.none)), onCheckAgain: true)
        XCTAssertEqual(store.state, .idle)
    }

    func testAFailedReadKeepsTheMark() {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: ShieldedAddressReading.Address.none)
        for failed in [ProfileShieldedAddressReadResult.notKnown, .notReady, .unsupported] {
            store.endMark(scope: a, read: failed, onCheckAgain: true)
            XCTAssertEqual(store.state(for: a), .unconfirmed(target: ShieldedAddressReading.Address.none))
        }
    }

    func testAReadOfAnotherScopeDoesNotEndTheMark() {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        store.endMark(scope: scope(identity: 6), read: .reading(reading(.own)), onCheckAgain: true)
        XCTAssertEqual(store.state(for: a), .unconfirmed(target: .own))
    }

    func testAnIntentWithoutAScopeIsRefusedWithoutAskingAnything() async {
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: scope(),
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution.outcome, .notSent(.scopeChanged))
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAnIntentForAnotherIdentityIsRefusedWithoutAskingAnything() async {
        store.setScope(scope(identity: 6))
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: scope(identity: 5),
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution.outcome, .notSent(.scopeChanged))
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAnIntentWhileWritingIsRefused() async {
        let a = scope()
        store.setScope(a)
        XCTAssertTrue(store.beginWriting(scope: a, kind: .holder(.publish)))
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: a,
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution.outcome, .notSent(.anotherWriteInFlight))
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    // MARK: - T8: the PIN and the fresh-read guard (AC-08, AC-09)

    private func intent(_ action: ProfileShieldedAddressAction, _ decided: ShieldedAddressReading,
                        in intentScope: IdentityShieldedScope? = nil) -> ProfileShieldedAddressIntent {
        ProfileShieldedAddressIntent(action: action, scope: intentScope ?? scope(), decided: decided)
    }

    func testACancelledPINReadsNothingWritesNothingAndReportsNoFailure() async {
        store.setScope(scope())
        authorizer.error = DWIdentityAuthorizer.AuthError.cancelled
        let execution = await store.execute(intent(.publish, reading(.none)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .cancelled, read: nil))
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(store.state, .idle)
    }

    func testAFailedPINReadsNothingAndWritesNothing() async {
        store.setScope(scope())
        authorizer.error = DWIdentityAuthorizer.AuthError.failed
        let execution = await store.execute(intent(.remove, reading(.own)))
        XCTAssertEqual(execution.outcome, .cancelled)
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAnIdentitySwitchedDuringThePINWritesNothingAndShowsTheNewIdentity() async {
        store.setScope(scope(identity: 5))
        authorizer.duringPrompt = { [unowned self] in self.store.setScope(self.scope(identity: 6)) }
        reader.results = [.reading(reading(.own))]
        let execution = await store.execute(intent(.publish, reading(.none), in: scope(identity: 5)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.scopeChanged),
                                                                  read: .reading(reading(.own))))
        XCTAssertEqual(reader.reads, [scope(identity: 6)])
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAManagerReplacedDuringThePINWritesNothing() async {
        store.setScope(scope(manager: managerA))
        authorizer.duringPrompt = { [unowned self] in self.store.setScope(self.scope(manager: self.managerB)) }
        let execution = await store.execute(intent(.publish, reading(.none), in: scope(manager: managerA)))
        XCTAssertEqual(execution.outcome, .notSent(.scopeChanged))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAScopeChangedDuringTheFreshReadWritesNothing() async {
        store.setScope(scope(identity: 5))
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        reader.beforeAnswer = { [unowned self] in
            self.reader.beforeAnswer = nil
            self.store.setScope(self.scope(identity: 6))
        }
        let execution = await store.execute(intent(.publish, reading(.none), in: scope(identity: 5)))
        XCTAssertEqual(execution.outcome, .notSent(.scopeChanged))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testTheFreshReadIsMadeAfterThePIN() async {
        store.setScope(scope())
        var readsAtPrompt = -1
        authorizer.duringPrompt = { [unowned self] in readsAtPrompt = self.reader.reads.count }
        reader.results = [.reading(reading(.none))]
        _ = await store.execute(intent(.publish, reading(.none)))
        XCTAssertEqual(readsAtPrompt, 0)
        XCTAssertEqual(reader.reads.first, scope())
    }

    func testAThirdAddressOnReplaceWritesNothingAndShowsTheFreshState() async {
        store.setScope(scope())
        var third = other
        third[0] = 9
        let fresh = ProfileShieldedAddressReadResult.reading(reading(.other(third)))
        reader.results = [fresh]
        let execution = await store.execute(intent(.replace, reading(.other(other))))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.stateChanged), read: fresh))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testEveryOtherShieldedStateStopsTheWrite() async {
        let decidedCases: [(intent: ProfileShieldedAddressIntent, fresh: ShieldedAddressReading)] = [
            (intent(.publish, reading(.none)), reading(.own)),
            (intent(.publish, reading(.none)), reading(.other(other))),
            (intent(.remove, reading(.own)), reading(.none)),
            (intent(.remove, reading(.own)), reading(.other(other))),
            (intent(.remove, reading(.other(other))), reading(.own)),
            (intent(.replace, reading(.other(other))), reading(.none)),
            (intent(.replace, reading(.other(other))), reading(.own)),
        ]
        for (decided, freshReading) in decidedCases {
            store.setScope(scope())
            reader.results = [.reading(freshReading)]
            let execution = await store.execute(decided)
            XCTAssertEqual(execution.outcome, .notSent(.stateChanged), "\(decided) → \(freshReading)")
        }
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAFreshReadThatFailsOrTimesOutWritesNothingAndIsNotKnown() async {
        store.setScope(scope())
        reader.results = [.notKnown]
        let execution = await store.execute(intent(.publish, reading(.none)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.couldNotCheck), read: .notKnown))
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAFreshReadThatIsNotReadyOrUnsupportedWritesNothing() async {
        for fresh in [ProfileShieldedAddressReadResult.notReady, .unsupported] {
            store.setScope(scope())
            reader.results = [fresh]
            let execution = await store.execute(intent(.publish, reading(.none)))
            XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.stateChanged), read: fresh))
        }
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testRemovingTheProfilesOnlyFieldIsNotSentWithTheReason() async {
        for decided in [reading(.own), reading(.other(other))] {
            store.setScope(scope())
            let fresh = ProfileShieldedAddressReadResult.reading(
                ShieldedAddressReading(address: decided.address, profileExists: true, hasOtherFields: false))
            reader.results = [fresh]
            let execution = await store.execute(intent(.remove, decided))
            XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.onlyField), read: fresh))
        }
        XCTAssertTrue(writer.writes.isEmpty)
    }

    // MARK: - T9: the write, its outcome and the read back (AC-02, AC-04, AC-12, AC-16)

    func testOnlyTheDisplayNameChangedDoesNotStopTheWrite() async {
        store.setScope(scope())
        // Decided on a profile with no other field; the fresh read finds a name was added meanwhile.
        reader.results = [.reading(reading(.none, profile: true, otherFields: true)), .reading(reading(.own))]
        let execution = await store.execute(intent(.publish, reading(.none, profile: true, otherFields: false)))
        XCTAssertEqual(execution.outcome, .confirmed)
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testReplacingTheOnlyFieldIsWritten() async {
        store.setScope(scope())
        reader.results = [.reading(reading(.other(other), otherFields: false)), .reading(reading(.own))]
        let execution = await store.execute(intent(.replace, reading(.other(other), otherFields: false)))
        XCTAssertEqual(execution.outcome, .confirmed)
        XCTAssertEqual(writer.writes.map(\.update), [.set(Data(repeating: 1, count: 43))])
    }

    func testPublishWritesTheDefaultAddressAndIsConfirmedByTheReadBack() async {
        store.setScope(scope())
        let back = ProfileShieldedAddressReadResult.reading(reading(.own, profile: true, otherFields: false))
        reader.results = [.reading(reading(.none, profile: false, otherFields: false)), back]
        let execution = await store.execute(intent(.publish, reading(.none, profile: false, otherFields: false)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .confirmed, read: back))
        XCTAssertEqual(writer.writes.count, 1)
        XCTAssertEqual(writer.writes.first?.update, .set(Data(repeating: 1, count: 43)))
        XCTAssertEqual(writer.writes.first?.identityId, scope().identityId)
        // No profile at the fresh read: the write creates one.
        XCTAssertEqual(writer.writes.first?.profileExists, false)
        XCTAssertEqual(store.state, .idle)
    }

    func testPublishingAgainWritesTheSameDefaultAddress() async {
        store.setScope(scope())
        for _ in 0..<2 {
            reader.results = [.reading(reading(.none)), .reading(reading(.own))]
            _ = await store.execute(intent(.publish, reading(.none)))
        }
        let address = Data(repeating: 1, count: 43)
        XCTAssertEqual(writer.writes.map(\.update), [.set(address), .set(address)])
    }

    func testRemoveRemovesOnlyTheAddressAndIsConfirmedWhenTheReadBackNamesNone() async {
        store.setScope(scope())
        let back = ProfileShieldedAddressReadResult.reading(reading(.none))
        reader.results = [.reading(reading(.own)), back]
        let execution = await store.execute(intent(.remove, reading(.own)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .confirmed, read: back))
        XCTAssertEqual(writer.writes.first?.update, .remove)
        XCTAssertEqual(writer.writes.first?.profileExists, true)
    }

    func testTheStoreIsWritingWhileTheWriteRunsAndRefusesASecondIntent() async {
        let a = scope()
        store.setScope(a)
        writer.hold = true
        reader.results = [.reading(reading(.none)), .reading(reading(.own))]
        let first = Task { await self.store.execute(self.intent(.publish, self.reading(.none))) }
        await settle()
        XCTAssertTrue(writer.isHeld)
        XCTAssertEqual(store.state(for: a), .writing(.holder(.publish)))

        let second = await store.execute(intent(.publish, reading(.none)))
        XCTAssertEqual(second.outcome, .notSent(.anotherWriteInFlight))
        XCTAssertEqual(authorizer.prompts, 1)

        writer.release()
        _ = await first.value
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testAnEditProfileSaveInFlightIsNotSentAndTheStateIsReadAgain() async {
        store.setScope(scope())
        writer.error = DWProfileUpdateCoordinator.CoordinatorError.writeInFlight
        let again = ProfileShieldedAddressReadResult.reading(reading(.none))
        reader.results = [.reading(reading(.none)), again]
        let execution = await store.execute(intent(.publish, reading(.none)))
        XCTAssertEqual(execution,
                       ProfileShieldedAddressExecution(outcome: .notSent(.anotherWriteInFlight), read: again))
        XCTAssertEqual(store.state, .idle)
    }

    func testTooFewCreditsIsACertainRefusalWithTheStateReadAgainAndNoMark() async {
        store.setScope(scope())
        writer.error = rejection(PlatformConsensusCode.identityInsufficientBalance)
        let again = ProfileShieldedAddressReadResult.reading(reading(.own))
        reader.results = [.reading(reading(.own)), again]
        let execution = await store.execute(intent(.remove, reading(.own)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .refusedCredits, read: again))
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(writer.writes.count, 1)
    }

    func testAnotherConsensusRefusalIsRefusedWithTheStateReadAgainAndNoMark() async {
        store.setScope(scope())
        writer.error = rejection(PlatformConsensusCode.duplicateUniqueIndex)
        let again = ProfileShieldedAddressReadResult.reading(reading(.own))
        reader.results = [.reading(reading(.none, profile: false)), again]
        let execution = await store.execute(intent(.publish, reading(.none, profile: false)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .refused, read: again))
        XCTAssertEqual(store.state, .idle)
    }

    func testOneClassifierSortsEveryPlatformRefusalForBothWritesThatCarryTheAddress() {
        let codes: [UInt32] = [
            PlatformConsensusCode.assetLockOutPointAlreadyConsumed, PlatformConsensusCode.documentNotFound,
            PlatformConsensusCode.duplicateUniqueIndex, PlatformConsensusCode.identityInsufficientBalance,
            PlatformConsensusCode.masternodeNotFound, PlatformConsensusCode.votePollNotFound,
            PlatformConsensusCode.votePollNotAvailableForVoting, PlatformConsensusCode.masternodeVotedTooManyTimes,
            PlatformConsensusCode.masternodeVoteAlreadyPresent, PlatformConsensusCode.masternodeIncorrectVotingAddress,
            PlatformConsensusCode.masternodeIncorrectVoterIdentityId, PlatformConsensusCode.addressNotEnoughFunds,
            PlatformConsensusCode.addressesNotEnoughFunds, 49_999,
        ]
        for code in codes {
            let expected: ProfileShieldedAddressRefusal =
                code == PlatformConsensusCode.identityInsufficientBalance ? .credits : .other
            XCTAssertEqual(ProfileShieldedAddressRefusal.of(rejection(code)), expected, "\(code)")
            XCTAssertEqual(DWProfileUpdateCoordinator.firstSaveOutcome(of: rejection(code)),
                           .refused(credits: expected == .credits), "\(code)")
        }
        for error: Error in [PlatformWalletError.unknown("connection lost"), FakeFailure()] {
            XCTAssertNil(ProfileShieldedAddressRefusal.of(error), "\(error)")
            XCTAssertEqual(DWProfileUpdateCoordinator.firstSaveOutcome(of: error), .unknown, "\(error)")
        }
    }

    func testAnErrorWithoutAConsensusCodeIsNotConfirmedNeverNotSent() async {
        let errors: [Error] = [
            PlatformWalletError.unknown("connection lost"),
            PlatformWalletError.unknown("profile must have at least 1 property"),
            PlatformWalletError.transactionBroadcastUnconfirmed("no answer"),
            FakeFailure(),
        ]
        for error in errors {
            let a = scope()
            store.setScope(nil)
            store.setScope(a)
            writer.error = error
            reader.results = [.reading(reading(.own))]
            let execution = await store.execute(intent(.remove, reading(.own)))
            XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .unconfirmed, read: nil), "\(error)")
            XCTAssertEqual(store.state(for: a), .unconfirmed(target: ShieldedAddressReading.Address.none))
        }
    }

    func testAReadBackThatFailsOrShowsAnotherStateSetsTheMark() async {
        for back in [ProfileShieldedAddressReadResult.notKnown, .reading(reading(.none))] {
            let a = scope()
            store.setScope(nil)
            store.setScope(a)
            reader.results = [.reading(reading(.none)), back]
            let execution = await store.execute(intent(.publish, reading(.none)))
            XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .unconfirmed, read: back))
            XCTAssertEqual(store.state(for: a), .unconfirmed(target: .own))
        }
    }

    func testNothingIsRetriedAfterAnUnknownOutcome() async {
        store.setScope(scope())
        writer.error = PlatformWalletError.unknown("connection lost")
        reader.results = [.reading(reading(.none))]
        _ = await store.execute(intent(.publish, reading(.none)))
        await settle()
        XCTAssertEqual(writer.writes.count, 1)
        XCTAssertEqual(authorizer.prompts, 1)
        XCTAssertEqual(reader.reads.count, 1)
    }

    func testAWriteWhoseScopeEndedMeanwhileLeavesNoMarkForTheNewScope() async {
        let a = scope(identity: 5)
        store.setScope(a)
        writer.hold = true
        writer.error = PlatformWalletError.unknown("connection lost")
        reader.results = [.reading(reading(.none))]
        let running = Task { await self.store.execute(self.intent(.publish, self.reading(.none), in: a)) }
        await settle()
        let b = scope(identity: 6)
        store.setScope(b)
        writer.release()
        let execution = await running.value
        XCTAssertNil(execution.read)
        XCTAssertEqual(store.state, .idle)
        XCTAssertEqual(store.state(for: b), .idle)
    }

    func testAMarkedChangeIsEndedByCheckAgainOnTheTarget() async {
        let a = scope()
        await markUnconfirmed(a)
        store.endMark(scope: a, read: .reading(reading(.own)), onCheckAgain: true)
        XCTAssertEqual(store.state, .idle)
    }

    // MARK: - The current scope after a scope refusal (AC-08, AC-14)

    func testARefusalForAnotherIdentityBeforeThePINReturnsTheCurrentScopesRead() async {
        store.setScope(scope(identity: 6))
        let current = ProfileShieldedAddressReadResult.reading(reading(.own))
        reader.results = [current]
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: scope(identity: 5),
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution, ProfileShieldedAddressExecution(outcome: .notSent(.scopeChanged), read: current))
        XCTAssertEqual(reader.reads, [scope(identity: 6)])
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testTheStoresScopeIsPublishedToItsObservers() {
        var seen: [IdentityShieldedScope?] = []
        let subscription = store.$scope.sink { seen.append($0) }
        store.setScope(scope(identity: 5))
        store.setScope(nil)
        XCTAssertEqual(seen, [nil, scope(identity: 5), nil])
        withExtendedLifetime(subscription) {}
    }

    /// Puts an unconfirmed mark for `markScope` through a write the SDK does not answer for certain.
    private func markUnconfirmed(_ markScope: IdentityShieldedScope) async {
        store.setScope(markScope)
        reader.results = [.reading(reading(.none))]
        writer.error = PlatformWalletError.unknown("connection lost")
        let execution = await store.execute(ProfileShieldedAddressIntent(action: .publish, scope: markScope,
                                                                         decided: reading(.none)))
        XCTAssertEqual(execution.outcome, .unconfirmed)
        writer.error = nil
    }

    // MARK: - The automatic write

    /// The admission the store is given; a test sets it to stand for the device's mark or the holder's mark.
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
        XCTAssertEqual(authorizer.prompts, 0)
        XCTAssertEqual(writer.writes, [RecordingWriter.Write(update: .set(Data(repeating: 1, count: 43)),
                                                             identityId: a.identityId, profileExists: true)])
        XCTAssertEqual(reader.reads.count, 2, "a fresh read before the write and a read back after it")
        XCTAssertEqual(store.state, .idle)
    }

    func testAnAutomaticWriteWithNoProfileCreatesOneHoldingOnlyTheAddress() async {
        let a = scope()
        store.setScope(a)
        reader.results = [.reading(reading(.none, profile: false, otherFields: false)), .reading(reading(.own))]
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
        XCTAssertEqual(store.state, .writing(ProfileShieldedAddressScopeKey(a), .automatic))
        XCTAssertEqual(store.state(for: a), .writing(.automatic))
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

    func testMyProfileOpenedBeforeOrDuringTheFreshReadWritesNothing() async {
        let a = scope()
        store.setScope(a)
        store.sectionOpened()
        let open = await automatic(a)
        XCTAssertEqual(open, .notSent(.profileOpen))
        XCTAssertTrue(reader.reads.isEmpty)
        store.sectionClosed()

        reader.results = [.reading(reading(.none))]
        reader.beforeAnswer = { [unowned self] in self.store.sectionOpened() }
        let openedDuringRead = await automatic(a)
        XCTAssertEqual(openedDuringRead, .notSent(.profileOpen))
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(store.state, .idle)
    }

    func testTheHoldersUnconfirmedMarkBeforeOrDuringTheFreshReadWritesNothingAndKeepsTheMark() async {
        let a = scope()
        store.setScope(a)
        store.setUnconfirmed(scope: a, target: .own)
        let marked = await automatic(a)
        XCTAssertEqual(marked, .notSent(.unconfirmedMark))
        XCTAssertTrue(reader.reads.isEmpty)

        store.setScope(nil)
        store.setScope(a)
        reader.results = [.reading(reading(.none))]
        reader.beforeAnswer = { [unowned self] in self.store.setUnconfirmed(scope: a, target: .own) }
        let markedDuringRead = await automatic(a)
        XCTAssertEqual(markedDuringRead, .notSent(.unconfirmedMark))
        XCTAssertTrue(writer.writes.isEmpty)
        XCTAssertEqual(store.state(for: a), .unconfirmed(target: .own), "the automatic write ended the holder's mark")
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
        XCTAssertTrue(store.beginWriting(scope: a, kind: .holder(.publish)))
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
        XCTAssertEqual(store.state, .idle, "never feature 2's «sent, not confirmed» mark")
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

    // MARK: - My Profile open count

    func testMyProfileIsOpenWhileAnyOpeningIsNotClosed() {
        XCTAssertFalse(store.isProfileOpen)
        store.sectionOpened()
        store.sectionOpened()
        store.sectionClosed()
        XCTAssertTrue(store.isProfileOpen)
        store.sectionClosed()
        XCTAssertFalse(store.isProfileOpen)
        store.sectionClosed()
        store.sectionOpened()
        XCTAssertTrue(store.isProfileOpen, "an extra close never makes a later opening count as closed")
    }
}
