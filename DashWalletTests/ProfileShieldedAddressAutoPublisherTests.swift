//
//  ProfileShieldedAddressAutoPublisherTests.swift
//  DashWalletTests
//
//  The session auto-publisher: one attempt per identity and network for the
//  run of the app, one more after a completed top-up that follows a credits
//  refusal, the outcome rule, the 60-second re-reads and its log lines.
//

@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ProfileShieldedAddressAutoPublisherTests: XCTestCase {
    private typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    private typealias FakeClock = ProfileShieldedAddressReaderTests.FakeClock

    @MainActor
    final class FakeStore: ProfileShieldedAutoPublishStore {
        var scope: IdentityShieldedScope? {
            didSet { if scope != oldValue { scopeEpoch &+= 1 } }
        }
        private(set) var scopeEpoch: UInt64 = 0
        /// Follows `scope` (a nil one as «no identity decided»), unless a test sets it.
        var decidedOverride: ProfileShieldedAddressStore.DecidedScope?
        var decidedScope: ProfileShieldedAddressStore.DecidedScope {
            decidedOverride ?? scope.map { .identity(ProfileShieldedAddressScopeKey($0)) } ?? .notYet
        }
        var scopeState: ProfileShieldedAddressScopeState = .idle
        var outcomes: [ProfileShieldedAddressAutomaticOutcome] = []
        var fallback: ProfileShieldedAddressAutomaticOutcome = .published
        var hold = false
        /// Runs when the automatic write is asked, e.g. to record the mark as the reader would.
        var onExecute: (() -> Void)?
        private(set) var executions: [IdentityShieldedScope] = []
        private var held: CheckedContinuation<Void, Never>?

        func state(for scope: IdentityShieldedScope) -> ProfileShieldedAddressScopeState { scopeState }

        /// What the publisher's admission answered when the write was asked, and again after a hold.
        private(set) var admissions: [ProfileShieldedAutomaticAdmission.Stop?] = []

        func executeAutomatic(scope: IdentityShieldedScope,
                              admit: @MainActor () -> ProfileShieldedAutomaticAdmission.Stop?) async
            -> ProfileShieldedAddressAutomaticOutcome {
            executions.append(scope)
            admissions.append(admit())
            onExecute?()
            if hold {
                await withCheckedContinuation { held = $0 }
                admissions.append(admit())
            }
            return outcomes.isEmpty ? fallback : outcomes.removeFirst()
        }

        func release() {
            held?.resume()
            held = nil
        }

        func reset() {
            decidedOverride = nil
            executions.removeAll()
            admissions.removeAll()
            outcomes.removeAll()
        }
    }

    private let manager = NSObject()
    private let suite = "ProfileShieldedAddressAutoPublisherTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: defaults)
    private let store = FakeStore()
    private let reader = FakeReader()
    private let clock = FakeClock()
    private var hasUsername = true
    /// When set, only this identity has a username.
    private var usernameIdentity: Data?
    private var otherWrite = false
    private var lines: [String] = []

    private lazy var autoPublisher = ProfileShieldedAddressAutoPublisher(
        store: store, reader: reader, record: record, clock: clock,
        sources: .init(hasRegisteredUsername: { [unowned self] scope in
                           self.hasUsername && (self.usernameIdentity.map { $0 == scope.identityId } ?? true)
                       },
                       isOtherWriteInFlight: { [unowned self] in self.otherWrite }),
        log: { [unowned self] in self.lines.append($0) })

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func scope(identity: UInt8 = 5, network: Network = .testnet) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 1, count: 32),
                              network: IdentityShieldedScope.networkKey(network),
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    private func tick(_ times: Int = 1) async {
        for _ in 0..<times { autoPublisher.tick() }
        await settle()
    }

    private func pass(_ seconds: TimeInterval) async {
        clock.pass(seconds)
        await settle()
    }

    private func ready(_ scope: IdentityShieldedScope? = nil) -> IdentityShieldedScope {
        let active = scope ?? self.scope()
        store.scope = active
        reader.defaultAddressValue = Data(repeating: 1, count: 43)
        return active
    }

    // MARK: - One attempt

    func testTheUsernameIsAskedForTheScopesIdentity() async {
        usernameIdentity = scope(identity: 5).identityId
        _ = ready(scope(identity: 6))
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=noUsername")
        _ = ready(scope(identity: 5))
        await tick()
        XCTAssertEqual(store.executions, [scope(identity: 5)])
    }

    func testTheStoreIsGivenTheAdmissionOfTheDevicesMarkAndAWriteOfTheScope() async {
        let active = ready()
        store.hold = true
        await tick()
        record.recordMark(active)
        store.release()
        await settle()
        XCTAssertEqual(store.admissions, [nil, .marked], "the write was not given the mark recorded while it ran")

        let other = ready(scope(identity: 6))
        store.reset()
        store.scopeState = .writing
        store.hold = false
        await tick()
        XCTAssertTrue(store.executions.isEmpty, "the table did not wait on the scope's write")
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=anotherWrite")
        store.scopeState = .idle
        await tick()
        XCTAssertEqual(store.executions, [other])
    }

    func testAnAttemptStoppedByTheDevicesMarkIsSkipped() async {
        _ = ready()
        store.outcomes = [.notSent(.marked)]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH skipped reason=marked"), "\(lines)")
    }

    func testAWipeClearsTheCreditsMessage() async {
        let active = ready()
        store.outcomes = [.refusedCredits]
        await tick()
        XCTAssertTrue(record.hasCreditsMessage(active))
        record.clearAll()
        XCTAssertFalse(record.hasCreditsMessage(active), "a wiped wallet's credits message stayed")
    }

    func testManyTicksWhileWritingCallTheStoreOnce() async {
        _ = ready()
        store.hold = true
        await tick(10)
        XCTAssertEqual(store.executions.count, 1)
        store.release()
        await tick(10)
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertEqual(lines.filter { $0 == "AUTO-PUBLISH submitted" }.count, 1)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH published"))
    }

    func testIsPublishingOnlyWhileAnAttemptRunsNotWhileReadingBack() async {
        _ = ready()
        store.outcomes = [.notConfirmed]
        store.hold = true
        XCTAssertFalse(autoPublisher.isPublishing)
        await tick()
        XCTAssertTrue(autoPublisher.isPublishing)
        store.release()
        await settle()
        XCTAssertFalse(autoPublisher.isPublishing)
        reader.results = [.notKnown]
        await pass(60)
        XCTAssertFalse(autoPublisher.isPublishing)
    }

    func testTheAttemptCountsAsPublishingFromTheTickThatDecidesIt() async {
        _ = ready()
        store.hold = true
        autoPublisher.tick()
        XCTAssertTrue(autoPublisher.isPublishing, "a save's gate could pass before the attempt's task started")
        await settle()
        store.release()
        await settle()
        XCTAssertFalse(autoPublisher.isPublishing)
    }

    func testNothingIsAskedOnDevnetWithoutAScopeOrWithTheMark() async {
        store.scope = nil
        await tick()
        _ = ready(scope(network: .devnet))
        await tick()
        let marked = ready()
        record.recordMark(marked)
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        XCTAssertEqual(lines, ["AUTO-PUBLISH skipped reason=noScope", "AUTO-PUBLISH skipped reason=networkNotAllowed",
                               "AUTO-PUBLISH skipped reason=marked"])
    }

    func testWaitsUseNoAttemptAndThePublishGoesOnOnceTheyEnd() async {
        let active = ready()
        hasUsername = false
        await tick()
        hasUsername = true
        reader.defaultAddressValue = nil
        await tick()
        reader.defaultAddressValue = Data(repeating: 1, count: 43)
        otherWrite = true
        await tick()
        otherWrite = false
        store.scopeState = .writing
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        store.scopeState = .idle
        await tick()
        XCTAssertEqual(store.executions, [active])
        XCTAssertEqual(Array(lines.prefix(3)), [
            "AUTO-PUBLISH waiting reason=noUsername", "AUTO-PUBLISH waiting reason=notReady",
            "AUTO-PUBLISH waiting reason=anotherWrite",
        ], "the store's own write and another write are one wait, logged once")
    }

    func testAWaitIsLoggedOncePerChange() async {
        _ = ready()
        hasUsername = false
        await tick(5)
        XCTAssertEqual(lines, ["AUTO-PUBLISH waiting reason=noUsername"])
    }

    func testAStopThatSignedNothingGivesTheAttemptBack() async {
        _ = ready()
        store.outcomes = [.notSent(.anotherWriteInFlight), .notSent(.writing), .notSent(.notReady), .published]
        await tick()
        await tick()
        await tick()
        await tick()
        XCTAssertEqual(store.executions.count, 4)
        await tick()
        XCTAssertEqual(store.executions.count, 4, "published: nothing more")
    }

    func testAScopeChangedStopGivesTheAttemptBackAndWaitsSixtySecondsForTheSameScope() async {
        _ = ready()
        store.outcomes = [.notSent(.scopeChanged)]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue scopeChanged"))
        // The store still holds the same scope while the host catches up: its ticks do not write again at once.
        await tick(5)
        XCTAssertEqual(store.executions.count, 1)
        await pass(60)
        XCTAssertEqual(store.executions.count, 2, "the attempt was given back: the same scope is tried after 60 s")
    }

    /// A `.scopeChanged` wait armed for `first`, then `change`; how many attempts the next tick adds.
    private func attemptsAfterAHostStop(then change: (IdentityShieldedScope) -> Void) async -> Int {
        let first = ready()
        store.outcomes = [.notSent(.scopeChanged)]
        await tick()
        let before = store.executions.count
        change(first)
        await tick()
        return store.executions.count - before
    }

    func testAHostStopWaitStandsWhileTheStoreKeepsItsScope() async {
        let added = await attemptsAfterAHostStop { first in store.scope = first }
        XCTAssertEqual(added, 0, "an equal scope again is no change")
    }

    func testAHostStopWaitEndsWhenTheSameIdentityComesWithAnotherManager() async {
        let otherManager = NSObject()
        let added = await attemptsAfterAHostStop { first in
            store.scope = IdentityShieldedScope(walletId: first.walletId, network: first.network,
                                                identityId: first.identityId, identityIndex: 0,
                                                managerInstance: ObjectIdentifier(otherManager))
        }
        XCTAssertEqual(added, 1, "the scope the store holds now is tried at once")
    }

    func testAHostStopEndsNoWaitWhenTheScopeWentAwayAndCameBackDuringTheWrite() async {
        let first = ready()
        store.hold = true
        store.outcomes = [.notSent(.scopeChanged)]
        await tick()
        store.scope = scope(identity: 6)
        store.scope = first
        store.hold = false
        store.release()
        await tick()
        XCTAssertEqual(store.executions, [first, first], "the scope changed since the attempt started: tried at once")
    }

    func testAFailedReadWaitStandsWhenTheScopeGoesAwayAndComesBack() async {
        let first = ready()
        store.outcomes = [.notSent(.readFailed)]
        await tick()
        store.scope = scope(identity: 6)
        store.scope = first
        await tick()
        XCTAssertEqual(store.executions, [first], "a failed read waits for the identity on the network")
    }

    // MARK: - Failed reads wait 60 s

    func testAFailedReadWaitsSixtySecondsWhateverTicksArriveAndUsesNoAttempt() async {
        _ = ready()
        store.outcomes = [.notSent(.readFailed), .notSent(.notDelivered)]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue readFailed"))
        await tick(5)
        await pass(30)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        await pass(30)
        XCTAssertEqual(store.executions.count, 2, "the 60 s timer ticks by itself")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue notDelivered"))
        await pass(60)
        XCTAssertEqual(store.executions.count, 3)
    }

    // MARK: - The one retry rule

    func testTheRetryRuleGivesEachReasonItsWait() {
        typealias Publisher = ProfileShieldedAddressAutoPublisher
        XCTAssertEqual(Publisher.retryDelay(.readFailed), 60)
        XCTAssertEqual(Publisher.retryDelay(.notDelivered), 60)
        XCTAssertEqual(Publisher.retryDelay(.scopeChanged), 60)
        XCTAssertEqual(Publisher.retryDelay(.unsupported), 60 * 60)
        for count in 1...5 {
            XCTAssertEqual(Publisher.retryDelay(.readBack(count: count)), 60, "read back \(count)")
        }
        XCTAssertEqual(Publisher.retryDelay(.readBack(count: 6)), 60 * 60)
        XCTAssertEqual(Publisher.retryDelay(.readBack(count: 40)), 60 * 60)
    }

    func testAWriteThatIsNotDeliveredIsTriedAgainAfterSixtySeconds() async {
        _ = ready()
        store.outcomes = [.notSent(.notDelivered), .published]
        await tick()
        await pass(59)
        XCTAssertEqual(store.executions.count, 1)
        await pass(1)
        XCTAssertEqual(store.executions.count, 2)
    }

    func testReadBacksWaitSixtySecondsFiveTimesThenAnHour() async {
        _ = ready()
        store.outcomes = [.notConfirmed]
        reader.fallback = .reading(ShieldedAddressReading(address: .none, profileExists: true))
        await tick()
        for _ in 1...5 { await pass(60) }
        XCTAssertEqual(reader.reads.count, 5, "the first five read backs wait 60 s each")
        await pass(60)
        await pass(30 * 60)
        XCTAssertEqual(reader.reads.count, 5, "the sixth read back waits an hour")
        await pass(30 * 60)
        XCTAssertEqual(reader.reads.count, 6)
        XCTAssertEqual(store.executions.count, 1, "a read back never writes again")
    }

    func testOneIdentitysLongWaitDoesNotHoldUpAnothersShortOne() async {
        let a = ready(scope(identity: 5)), b = scope(identity: 6)
        store.outcomes = [.notSent(.unsupported), .notSent(.readFailed), .published]
        await tick()
        store.scope = b
        await tick()
        XCTAssertEqual(store.executions, [a, b])
        await pass(60)
        XCTAssertEqual(store.executions, [a, b, b], "b's 60 s retry waited for a's hour")
    }

    func testANetworkThatCannotHoldTheAddressIsAskedAgainOnlyAfterAnHour() async {
        _ = ready()
        store.outcomes = [.notSent(.unsupported), .published]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue unsupported"), "\(lines)")
        await pass(60)
        await tick()
        await pass(30 * 60)
        await tick()
        XCTAssertEqual(store.executions.count, 1, "an unsupported network was asked again within the hour")
        await pass(30 * 60)
        XCTAssertEqual(store.executions.count, 2, "a protocol upgrade during the run was never noticed")
    }

    // MARK: - Outcomes

    func testTheOwnAddressAlreadyThereWritesNothingAndStops() async {
        let active = ready()
        store.outcomes = [.alreadyPublished]
        store.onExecute = { [unowned self] in self.record.recordMark(active) }
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH skipped reason=own"), "\(lines)")
        XCTAssertFalse(lines.contains("AUTO-PUBLISH published"), "the app wrote nothing")
        await tick()
        await pass(60)
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH skipped reason=marked")
    }

    func testOnlyAnAttemptThatSignedAWriteLogsSubmitted() async {
        let unsigned: [ProfileShieldedAddressAutomaticOutcome] = [
            .alreadyPublished, .anotherAddress, .notSent(.scopeChanged), .notSent(.readFailed),
            .notSent(.unsupported), .notSent(.notReady), .notSent(.writing), .notSent(.anotherWriteInFlight),
            .notSent(.notDelivered), .notSent(.marked),
        ]
        for outcome in unsigned {
            let publisher = freshPublisher()
            _ = ready()
            store.outcomes = [outcome]
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions.count, 1, "\(outcome)")
            XCTAssertFalse(lines.contains("AUTO-PUBLISH submitted"), "\(outcome): \(lines)")
            store.reset()
            lines.removeAll()
        }
        let signed: [(ProfileShieldedAddressAutomaticOutcome, String)] = [
            (.published, "AUTO-PUBLISH published"), (.refusedCredits, "AUTO-PUBLISH refused kind=credits"),
            (.refused, "AUTO-PUBLISH refused kind=other"), (.notConfirmed, "AUTO-PUBLISH notConfirmed"),
        ]
        for (outcome, line) in signed {
            let publisher = freshPublisher()
            _ = ready()
            store.outcomes = [outcome]
            publisher.tick()
            await settle()
            let submitted = lines.firstIndex(of: "AUTO-PUBLISH submitted")
            XCTAssertNotNil(submitted, "\(outcome): \(lines)")
            XCTAssertEqual(lines.filter { $0 == "AUTO-PUBLISH submitted" }.count, 1, "\(outcome)")
            XCTAssertLessThan(submitted ?? .max, lines.firstIndex(of: line) ?? -1, "\(outcome): \(lines)")
            store.reset()
            lines.removeAll()
        }
    }

    /// A publisher with a run of its own over the shared fakes, so each case has its own attempt.
    private func freshPublisher() -> ProfileShieldedAddressAutoPublisher {
        defaults.removePersistentDomain(forName: suite)
        return ProfileShieldedAddressAutoPublisher(
            store: store, reader: reader, record: record, clock: clock,
            sources: .init(hasRegisteredUsername: { [unowned self] _ in self.hasUsername },
                           isOtherWriteInFlight: { [unowned self] in self.otherWrite }),
            log: { [unowned self] in self.lines.append($0) })
    }

    func testAnotherAddressIsSkipped() async {
        let active = ready()
        store.outcomes = [.anotherAddress]
        store.onExecute = { [unowned self] in self.record.recordMark(active) }
        await tick()
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH skipped reason=another"))
    }

    func testACreditsRefusalSetsTheMessageAndNoMarkAndTheNextRunTriesAgain() async {
        let active = ready()
        store.outcomes = [.refusedCredits]
        await tick()
        XCTAssertFalse(record.isMarked(active), "a top-up could never be followed by a publish")
        XCTAssertTrue(record.hasCreditsMessage(active))
        XCTAssertTrue(lines.contains("AUTO-PUBLISH refused kind=credits"))
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(record.hasCreditsMessage(active), "the message stays until closed or no longer applying")
        // The next run of the app, after a top-up for one.
        let nextRun = freshPublisher()
        store.outcomes = [.published]
        nextRun.tick()
        await settle()
        XCTAssertEqual(store.executions.count, 2, "the next run did not try again")
    }

    // MARK: - A completed top-up after a credits refusal

    private func topUp(_ scope: IdentityShieldedScope, wallet: Data? = nil) async {
        autoPublisher.topUpCompleted(walletId: wallet ?? scope.walletId, network: scope.network,
                                     identityId: scope.identityId)
        await settle()
    }

    func testACompletedTopUpAfterACreditsRefusalTriesOnceMoreInTheSameRun() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        await tick()
        await topUp(active)
        XCTAssertEqual(store.executions, [active, active], "the top-up did not lead to a retry")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH topUp attempt given back"))
        await topUp(active)
        await tick()
        XCTAssertEqual(store.executions.count, 2, "a second top-up after a written retry wrote again")
    }

    func testEachCompletedTopUpAllowsOneWriteAndOnlyAfterACreditsRefusal() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .refusedCredits, .published]
        await tick()
        await topUp(active)
        await tick(3)
        XCTAssertEqual(store.executions.count, 2, "one top-up gave more than one write")
        await topUp(active)
        XCTAssertEqual(store.executions.count, 3, "a top-up after a second credits refusal gave no retry")
    }

    func testATopUpGivesNoRetryAfterAnUnknownOutcomeOrAnotherRefusal() async {
        for outcome: ProfileShieldedAddressAutomaticOutcome in [.refused, .notConfirmed, .published] {
            let publisher = freshPublisher()
            let active = ready()
            store.outcomes = [outcome]
            reader.results = [.notKnown]
            publisher.tick()
            await settle()
            publisher.topUpCompleted(walletId: active.walletId, network: active.network,
                                     identityId: active.identityId)
            await settle()
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions, [active], "\(outcome): a top-up led to a second write")
            store.reset()
        }
    }

    func testATopUpOfAnotherIdentityNetworkOrWalletGivesNoRetry() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        await tick()
        await topUp(scope(identity: 6))
        await topUp(scope(network: .mainnet))
        await topUp(active, wallet: Data(repeating: 2, count: 32))
        await tick()
        XCTAssertEqual(store.executions, [active])
        await topUp(active)
        XCTAssertEqual(store.executions, [active, active], "the refusal was used up by another scope's top-up")
    }

    func testATopUpAfterAWipeOfTheWalletGivesNoRetry() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        await tick()
        ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
        await topUp(active)
        XCTAssertEqual(store.executions, [active], "a top-up after a wipe wrote again")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH topUp ignored reason=cleared"))
    }

    func testAGrantWaitingWhenTheWalletOrTheDeviceIsWipedWritesNothing() async {
        for wipeAll in [false, true] {
            let publisher = freshPublisher()
            let active = ready()
            store.outcomes = [.refusedCredits, .published]
            publisher.tick()
            await settle()
            // The grant cannot be used at once: another profile write holds it.
            otherWrite = true
            publisher.topUpCompleted(walletId: active.walletId, network: active.network, identityId: active.identityId)
            await settle()
            let wiper = ProfileShieldedAddressPublishRecord(defaults: defaults)
            if wipeAll { wiper.clearAll() } else { wiper.clear(walletIdHex: active.walletId.hexEncodedString()) }
            otherWrite = false
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions, [active], "wipeAll=\(wipeAll): a grant from before the wipe wrote")
            store.reset()
        }
    }

    func testAWipeOfAnotherWalletKeepsTheRetry() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        await tick()
        ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: String(repeating: "02", count: 32))
        await topUp(active)
        XCTAssertEqual(store.executions, [active, active], "another wallet's wipe blocked the retry")
    }

    func testATopUpThatCompletesWhileTheRefusedWriteRunsRetriesOnce() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .refusedCredits, .published]
        store.hold = true
        await tick()
        await topUp(active)
        XCTAssertEqual(store.executions, [active], "the top-up wrote while the attempt ran")
        store.hold = false
        store.release()
        await settle()
        XCTAssertEqual(store.executions, [active, active], "a top-up during the refused write gave no retry")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH topUp attempt given back"))
        // That retry was refused for credits too: the next top-up retries once more.
        await topUp(active)
        XCTAssertEqual(store.executions.count, 3)
        await topUp(active)
        await tick()
        XCTAssertEqual(store.executions.count, 3, "a top-up after a written retry wrote again")
    }

    func testATopUpBetweenTheDecisionAndTheWritesStartCountsForThatAttempt() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        // Decided, the attempt's task not started yet: the top-up lands in between.
        autoPublisher.tick()
        autoPublisher.topUpCompleted(walletId: active.walletId, network: active.network, identityId: active.identityId)
        await settle()
        XCTAssertEqual(store.executions, [active, active], "a top-up before the write started was lost")
    }

    func testAGrantedAttemptThatSignsNothingKeepsItsGrantAndItsWipeFence() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .notSent(.notDelivered), .published]
        await tick()
        await topUp(active)
        XCTAssertEqual(store.executions.count, 2, "the grant did not lead to a write")
        // Nothing was signed: the grant stands, still fenced by the refusal's ticket.
        ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions.count, 2, "a grant from before the wipe wrote after it")
    }

    func testAGrantedAttemptThatSignsNothingIsTriedAgainAndAPublishedOneLeavesNoGrant() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .notSent(.notDelivered), .published]
        await tick()
        await topUp(active)
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions, [active, active, active], "a write that never left the wallet used the grant up")
        await topUp(active)
        await tick()
        XCTAssertEqual(store.executions.count, 3)
    }

    func testAGrantedAttemptThatFindsAnAddressAlreadyThereKeepsItsGrantAndItsWipeFence() async {
        for found in [ProfileShieldedAddressAutomaticOutcome.alreadyPublished, .anotherAddress] {
            let publisher = freshPublisher()
            let active = ready()
            store.outcomes = [.refusedCredits, found, .published]
            publisher.tick()
            await settle()
            publisher.topUpCompleted(walletId: active.walletId, network: active.network, identityId: active.identityId)
            await settle()
            XCTAssertEqual(store.executions.count, 2, "\(found)")
            ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions.count, 2, "\(found): a grant from before the wipe wrote after it")
            store.reset()
        }
    }

    func testTopUpsFromTwoWalletsDuringTheAttemptKeepTheScopesOne() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        store.hold = true
        await tick()
        await topUp(active)
        await topUp(active, wallet: Data(repeating: 2, count: 32))
        store.hold = false
        store.release()
        await settle()
        XCTAssertEqual(store.executions, [active, active], "another wallet's top-up erased the scope wallet's one")
    }

    func testATopUpDuringAnAttemptThatIsNotRefusedForCreditsGivesNothing() async {
        let active = ready()
        store.outcomes = [.refused]
        store.hold = true
        await tick()
        await topUp(active)
        store.hold = false
        store.release()
        await settle()
        await tick()
        XCTAssertEqual(store.executions, [active])
    }

    func testTheCreditsMessageEndsWithAnySignedOutcomeButANewCreditsRefusal() async {
        let cases: [(ProfileShieldedAddressAutomaticOutcome, Bool)] = [
            (.refusedCredits, true), (.refused, false), (.notConfirmed, false), (.published, false),
            (.notSent(.readFailed), true), (.notSent(.notDelivered), true),
        ]
        for (outcome, stays) in cases {
            let publisher = freshPublisher()
            let active = ready()
            // A message an earlier refusal (this run's or the last one's) left standing.
            record.setCreditsMessage(active, since: record.ticket(active))
            store.outcomes = [outcome]
            reader.results = [.notKnown]
            publisher.tick()
            await settle()
            XCTAssertEqual(record.hasCreditsMessage(active), stays,
                           "\(outcome): the message promises a retry the run \(stays ? "has" : "no longer has")")
            store.reset()
        }
    }

    func testARetryAfterATopUpThatIsRefusedForAnotherReasonEndsTheMessage() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .refused]
        await tick()
        XCTAssertTrue(record.hasCreditsMessage(active))
        await topUp(active)
        XCTAssertEqual(store.executions.count, 2)
        XCTAssertFalse(record.hasCreditsMessage(active), "the message still promised a retry after the run's last write")
    }

    func testClosingTheMessageKeepsTheRetryATopUpBrings() async {
        let active = ready()
        store.outcomes = [.refusedCredits, .published]
        await tick()
        record.clearCreditsMessage(active)
        await topUp(active)
        XCTAssertEqual(store.executions, [active, active], "closing the message cancelled the retry")
    }

    func testATopUpBeforeAnyCreditsRefusalChangesNothing() async {
        let active = ready()
        await topUp(active)
        XCTAssertTrue(store.executions.isEmpty, "a top-up alone started a write")
        store.outcomes = [.refused]
        await tick()
        await topUp(active)
        XCTAssertEqual(store.executions, [active])
    }

    func testACreditsRefusalThatEndsAfterAWipeRecordsNoMark() async {
        let active = ready()
        store.outcomes = [.refusedCredits]
        store.hold = true
        await tick()
        ProfileShieldedAddressPublishRecord(defaults: defaults).clearAll()
        store.release()
        await settle()
        XCTAssertFalse(record.isMarked(active), "the wipe came after the attempt started: no mark is written back")
        XCTAssertFalse(record.hasCreditsMessage(active), "nor a credits message")
    }

    func testAnotherWalletNetworkOrIdentityClearsTheCreditsMessage() async {
        let otherWallet = IdentityShieldedScope(walletId: Data(repeating: 2, count: 32),
                                                network: IdentityShieldedScope.networkKey(.testnet),
                                                identityId: Data(repeating: 5, count: 32), identityIndex: 0,
                                                managerInstance: ObjectIdentifier(manager))
        for next in [scope(identity: 6), scope(network: .mainnet), otherWallet] {
            let publisher = freshPublisher()
            let active = ready()
            store.outcomes = [.refusedCredits]
            publisher.tick()
            await settle()
            XCTAssertTrue(record.hasCreditsMessage(active))
            store.scope = next
            publisher.tick()
            await settle()
            XCTAssertFalse(record.hasCreditsMessage(active), "the message stayed for \(String(describing: next))")
            store.reset()
            lines.removeAll()
        }
    }

    func testADecidedNoActiveIdentityClearsEveryCreditsMessage() async {
        let publisher = freshPublisher()
        let active = ready()
        store.outcomes = [.refusedCredits]
        publisher.tick()
        await settle()
        store.scope = nil
        store.decidedOverride = .noIdentity
        publisher.tick()
        await settle()
        XCTAssertFalse(record.hasCreditsMessage(active), "a wallet or network with no identity kept the old message")
    }

    func testACreditsRefusalThatEndsAfterNoIdentityWasDecidedLeavesNoMessage() async {
        let active = ready()
        store.outcomes = [.refusedCredits]
        store.hold = true
        await tick()
        store.scope = nil
        store.decidedOverride = .noIdentity
        store.release()
        await settle()
        XCTAssertFalse(record.hasCreditsMessage(active), "a refusal of an identity no longer active left its message")
    }

    func testNoScopeForAWhileKeepsTheCreditsMessage() async {
        let publisher = freshPublisher()
        let active = ready()
        store.outcomes = [.refusedCredits]
        publisher.tick()
        await settle()
        store.scope = nil
        publisher.tick()
        await settle()
        XCTAssertTrue(record.hasCreditsMessage(active), "a scope reset is not another scope")
    }

    func testAnotherRefusalUsesTheAttemptWithNoMarkAndNoReadBack() async {
        let active = ready()
        store.outcomes = [.refused]
        await tick()
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertFalse(record.isMarked(active))
        XCTAssertFalse(record.hasCreditsMessage(active))
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH refused kind=other"))
        XCTAssertEqual(lines.last, "AUTO-PUBLISH skipped reason=attemptUsed")
    }

    func testAnUnknownOutcomeIsOnlyReadBackEverySixtySecondsUntilItShowsTheAddress() async {
        let active = ready()
        store.outcomes = [.notConfirmed]
        reader.results = [.reading(ShieldedAddressReading(address: .none, profileExists: true)),
                          .notKnown, .reading(ShieldedAddressReading(address: .own, profileExists: true))]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH notConfirmed"))
        await tick(3)
        XCTAssertTrue(reader.reads.isEmpty, "no read back before 60 s, a foreground tick included")
        await pass(60)
        XCTAssertEqual(reader.reads, [active])
        await pass(60)
        await pass(60)
        XCTAssertEqual(reader.reads.count, 3)
        await pass(60)
        await tick()
        XCTAssertEqual(reader.reads.count, 3, "the own address read back ends the re-reads")
        XCTAssertEqual(store.executions.count, 1, "a read back is never written again")
        XCTAssertEqual(lines.filter { $0.hasPrefix("AUTO-PUBLISH readBack") },
                       ["AUTO-PUBLISH readBack result=none", "AUTO-PUBLISH readBack result=failed",
                        "AUTO-PUBLISH readBack result=own"])
    }

    // MARK: - The attempt outlives a switch

    func testASwitchAwayAndBackGivesNoNewAttempt() async {
        let active = ready()
        store.outcomes = [.refused]
        await tick()
        for away in [nil, scope(identity: 6), scope(network: .mainnet)] {
            store.scope = away
            await tick()
            store.scope = active
            await tick()
        }
        XCTAssertEqual(store.executions, [active, scope(identity: 6), scope(network: .mainnet)],
                       "only another identity or network gets an attempt of its own")
    }

    // MARK: - A tick during the publisher's own operation

    func testATickDuringAnAttemptIsDecidedWhenTheAttemptEnds() async {
        let first = ready()
        store.hold = true
        store.outcomes = [.notSent(.scopeChanged)]
        await tick()
        let second = ready(scope(identity: 6))
        store.hold = false
        autoPublisher.tick()
        await settle()
        XCTAssertEqual(store.executions, [first], "the tick only waits while the attempt runs")
        store.release()
        await settle()
        XCTAssertEqual(store.executions, [first, second], "the waiting tick is decided once the attempt ends")
    }

    func testATickDuringAReadBackIsDecidedWhenTheReadEnds() async {
        let first = ready()
        store.outcomes = [.notConfirmed]
        await tick()
        var second: IdentityShieldedScope?
        reader.results = [.notKnown]
        reader.beforeAnswer = { [unowned self] in
            self.reader.beforeAnswer = nil
            second = self.ready(self.scope(identity: 6))
            self.autoPublisher.tick()
        }
        await pass(60)
        XCTAssertEqual(reader.reads, [first])
        XCTAssertEqual(store.executions, [first, second].compactMap { $0 },
                       "the tick that arrived during the read back is decided once the read ends")
    }

    func testNoTickDuringAnOperationDecidesNothingMoreWhenItEnds() async {
        _ = ready()
        store.outcomes = [.notSent(.anotherWriteInFlight)]
        store.hold = true
        await tick()
        store.release()
        await settle()
        XCTAssertEqual(store.executions.count, 1, "without a tick during the attempt nothing is decided again")
    }

    func testAnotherIdentityHasItsOwnAttempt() async {
        let first = ready()
        store.outcomes = [.refused, .refused]
        await tick()
        let second = ready(scope(identity: 6))
        await tick()
        XCTAssertEqual(store.executions, [first, second])
    }
}
