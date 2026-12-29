//
//  ProfileShieldedAddressAutoPublisherTests.swift
//  DashWalletTests
//
//  The session auto-publisher: one attempt per identity and network for the
//  run of the app, one more after each rise of the identity's credits that
//  follows a credits refusal, the outcome rule, the 60-second re-reads and its
//  log lines.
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
    /// The identity's credits; a read from Platform answers `creditsOnPlatform` when set, else
    /// these, and makes its answer the value. A read fails while `creditsReadFails` is set.
    private var credits: UInt64? = 1_000
    private var creditsOnPlatform: UInt64?
    private var creditsReadFails = false
    private var creditsReads = 0
    private var lines: [String] = []

    private lazy var autoPublisher = ProfileShieldedAddressAutoPublisher(
        store: store, reader: reader, record: record, clock: clock,
        sources: .init(hasRegisteredUsername: { [unowned self] scope in
                           self.hasUsername && (self.usernameIdentity.map { $0 == scope.identityId } ?? true)
                       },
                       isOtherWriteInFlight: { [unowned self] in self.otherWrite },
                       readIdentityCredits: { [unowned self] _ in await self.readCredits() }),
        log: { [unowned self] in self.lines.append($0) })

    /// While set, a read waits until the test lets it go.
    private var holdCreditsRead = false
    private var heldRead: CheckedContinuation<Void, Never>?

    /// Run once at the start of the credits read of that number (from 1), before it waits, fails or answers.
    private var atRead: [Int: () -> Void] = [:]

    /// A completed top-up or the foreground: the publisher reads the credits now, and Platform answers `value`.
    private func readNow(_ value: UInt64?, by publisher: ProfileShieldedAddressAutoPublisher? = nil) async {
        credits = value
        (publisher ?? autoPublisher).readCreditsIfARefusalWaits()
        await settle()
    }

    /// A credits refusal of the active scope with Platform answering `value`; the store answers `outcomes` after it.
    private func refused(at value: UInt64, then outcomes: [ProfileShieldedAddressAutomaticOutcome]) async
        -> IdentityShieldedScope {
        let active = ready()
        credits = value
        store.outcomes = [.refusedCredits] + outcomes
        await tick()
        return active
    }

    /// Starts an event read of the credits that answers only when the test resumes it.
    private func heldEventRead() async -> CheckedContinuation<Void, Never>? {
        holdCreditsRead = true
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        defer { (heldRead, holdCreditsRead) = (nil, false) }
        return heldRead
    }

    private func readCredits() async -> UInt64? {
        creditsReads += 1
        atRead.removeValue(forKey: creditsReads)?()
        if holdCreditsRead { await withCheckedContinuation { heldRead = $0 } }
        guard !creditsReadFails else { return nil }
        if let creditsOnPlatform { credits = creditsOnPlatform }
        return credits
    }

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

    func testTheAttemptCountsAsPublishingFromTheStoresReadOnNotDuringTheCreditsRead() async {
        _ = ready()
        holdCreditsRead = true
        store.hold = true
        await tick()
        XCTAssertFalse(autoPublisher.isPublishing, "a save was held for a credits read that signs nothing")
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await settle()
        XCTAssertTrue(autoPublisher.isPublishing, "a save's gate could pass while the store reads and writes")
        store.release()
        await settle()
        XCTAssertFalse(autoPublisher.isPublishing)
    }

    /// Fable's failure matrix for the Save gate and the credits read (ledger #81): a save that passed its gate while
    /// the credits were read goes first, and nothing is signed by the attempt.
    func testASaveThatPassedItsGateDuringTheCreditsReadGoesFirst() async {
        let active = ready()
        holdCreditsRead = true
        await tick()
        otherWrite = true
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await settle()
        XCTAssertTrue(store.executions.isEmpty, "the attempt wrote under a pending save")
        XCTAssertFalse(autoPublisher.isPublishing)
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=anotherWrite")
        // The save's end ticks: a new attempt reads the credits again and writes, with no 60 s wait.
        otherWrite = false
        await tick()
        XCTAssertEqual(creditsReads, 2)
        XCTAssertEqual(store.executions, [active])
    }

    func testASaveThatBeganAndEndedDuringTheCreditsReadLetsTheAttemptGoOn() async {
        let active = ready()
        holdCreditsRead = true
        await tick()
        // The save's start and end each tick while the attempt reads the credits.
        otherWrite = true
        await tick()
        otherWrite = false
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await settle()
        XCTAssertEqual(store.executions, [active])
    }

    func testAGrantedAttemptThatYieldsToASaveKeepsItsGrantAndIsCountedOnce() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits]
        store.fallback = .refusedCredits
        await tick()
        // The rise is read; the read before the granted write is held.
        atRead[creditsReads + 2] = { [unowned self] in self.holdCreditsRead = true }
        await readNow(150)
        XCTAssertNotNil(heldRead, "the granted attempt did not read the credits before its write")
        otherWrite = true
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await settle()
        XCTAssertEqual(store.executions, [active], "the granted attempt wrote under a pending save")
        otherWrite = false
        await tick()
        XCTAssertEqual(store.executions, [active, active], "the grant was lost when the attempt yielded")
        // Two more rises spend the cap: the yielded attempt was not counted.
        for _ in 0..<2 {
            await readNow((credits ?? 0) + 10)
        }
        XCTAssertEqual(store.executions.count, 4)
        await readNow((credits ?? 0) + 10)
        XCTAssertEqual(store.executions.count, 4)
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
                           isOtherWriteInFlight: { [unowned self] in self.otherWrite },
                           readIdentityCredits: { [unowned self] _ in await self.readCredits() }),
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

    // MARK: - A rise of the identity's credits after a credits refusal (Roman, 2026-12-28)

    func testOneRiseOfTheCreditsAfterACreditsRefusalAllowsOneMoreWrite() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        XCTAssertEqual(store.executions, [active])
        await readNow(150)
        XCTAssertEqual(store.executions, [active, active], "the rise did not lead to a retry")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsRose attempt given back"))
        await readNow(300)
        await tick(3)
        XCTAssertEqual(store.executions.count, 2, "a later rise after a written retry wrote again")
    }

    func testNoRiseOfTheCreditsGivesNoRetry() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits]
        await tick()
        for _ in 0..<3 {
            await pass(60)
            await tick()
        }
        await readNow(90)
        XCTAssertEqual(store.executions, [active], "a retry without a rise of the credits")
    }

    func testEachRiseAllowsOneWriteAndASecondRefusalWaitsForTheNextRise() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .refusedCredits, .published]
        await tick()
        await readNow(110)
        await tick(3)
        XCTAssertEqual(store.executions.count, 2, "one rise gave more than one write")
        await tick()
        XCTAssertEqual(store.executions.count, 2)
        await readNow(120)
        XCTAssertEqual(store.executions, [active, active, active])
    }

    /// Questions 1–3 of the review close by the one rule: whatever adds the credits — a top-up that ended «sent, not
    /// confirmed» and landed later, a stuck top-up whose lock was already consumed, a Core Send from another of the
    /// wallet's identities — the rise the app reads from Platform afterwards is what allows the write.
    func testARiseThatLandsLaterIsSeenByTheCreditsReadsWhileTheRefusalWaits() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        XCTAssertEqual(creditsReads, 2, "the credits were not read before the write and right after the refusal")
        creditsOnPlatform = 150
        await pass(60)
        XCTAssertEqual(creditsReads, 4, "the credits were not read on the timer and right before the retry")
        XCTAssertEqual(store.executions, [active, active], "credits that landed later gave no retry")
        await pass(60)
        XCTAssertEqual(creditsReads, 4, "the credits were still read after the retry")
    }

    func testTheCreditsAreReadEverySixtySecondsFiveTimesThenEveryFiveMinutes() async {
        _ = ready()
        credits = 100
        store.outcomes = [.refusedCredits]
        await tick()
        for _ in 0..<6 { await pass(60) }
        XCTAssertEqual(creditsReads, 8, "one read before the write, one after the refusal, then one per timer")
        // The 30 s sleeps are each read's time limit.
        XCTAssertEqual(clock.sleeps.filter { $0 != ProfileShieldedAddressReader.timeLimit },
                       [60, 60, 60, 60, 60, 300, 300], "the reads after the fifth did not wait five minutes")
    }

    func testATopUpDuringTheRefusedWriteCounts() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        store.hold = true
        await tick()
        // The top-up lands while the write runs; the read right after the refusal sees it.
        creditsOnPlatform = 150
        store.hold = false
        store.release()
        await settle()
        XCTAssertEqual(store.executions, [active, active], "a top-up during the refused write gave no retry")
    }

    func testATopUpWhileTheCreditsAreReadAfterTheRefusalIsReadToo() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        // Only the read after the refusal is held: the one before the write answers.
        store.onExecute = { [unowned self] in self.holdCreditsRead = true }
        await tick()
        store.onExecute = nil
        XCTAssertNotNil(heldRead, "the credits were not read after the refusal")
        // The refusal waits from its outcome on: a completed top-up during that read is read too.
        holdCreditsRead = false
        let readsBefore = creditsReads
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        XCTAssertEqual(creditsReads, readsBefore + 1, "a top-up during the read after the refusal was dropped")
        creditsOnPlatform = 150
        heldRead?.resume()
        heldRead = nil
        await settle()
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        XCTAssertEqual(store.executions, [active, active])
    }

    func testTheCreditsAreReadRightBeforeTheWriteSoATopUpDuringItCounts() async {
        let active = ready()
        creditsOnPlatform = 100
        store.outcomes = [.refusedCredits, .published]
        store.hold = true
        await tick()
        XCTAssertEqual(creditsReads, 1, "the credits were not read before the write")
        creditsOnPlatform = 150
        store.hold = false
        store.release()
        await settle()
        XCTAssertEqual(store.executions, [active, active],
                       "a top-up during the write gave no retry after an older higher balance the app saw")
    }

    func testATopUpOrTheForegroundStartsTheShortReadsAgain() async {
        _ = ready()
        credits = 100
        store.outcomes = [.refusedCredits]
        await tick()
        for _ in 0..<6 { await pass(60) }
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        await pass(60)
        let waits = clock.sleeps.filter { $0 != ProfileShieldedAddressReader.timeLimit }
        XCTAssertEqual(Array(waits.suffix(2)), [60, 60], "the reads after a top-up did not start short again")
    }

    func testACreditsReadThatDoesNotAnswerEndsAtTheTimeLimitAndFreesThePublisher() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits]
        store.onExecute = { [unowned self] in self.holdCreditsRead = true }
        await tick()
        store.onExecute = nil
        XCTAssertNotNil(heldRead, "the read after the refusal did not start")
        // The read hangs: its time limit ends the wait, and the publisher decides again.
        await pass(ProfileShieldedAddressReader.timeLimit)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsCheck read timedOut"))
        _ = ready(scope(identity: 6))
        holdCreditsRead = false
        store.outcomes = [.published]
        await tick()
        XCTAssertEqual(store.executions, [active, scope(identity: 6)], "a hung credits read held the publisher")
        heldRead?.resume()
        heldRead = nil
    }

    func testACreditsAnswerAfterTheDeadlineIsNotUsedEvenBeforeTheTimerRuns() async {
        _ = ready()
        holdCreditsRead = true
        await tick()
        XCTAssertNotNil(heldRead, "the read before the write did not start")
        // The limit passed while the timer had no chance to run: its sleep is still pending.
        clock.now += ProfileShieldedAddressReader.timeLimit + 1
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await settle()
        XCTAssertTrue(store.executions.isEmpty, "a credits answer after the deadline let the write go on")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsCheck read timedOut"))
    }

    func testTheCreditsDeadlineCountsFromTheReadsStartNotFromTheTimersStart() async {
        _ = ready()
        let sleepsBefore = clock.sleeps.count
        holdCreditsRead = true
        // The read takes 20 s before the timer task gets to run.
        atRead[creditsReads + 1] = { [unowned self] in self.clock.now += 20 }
        await tick()
        XCTAssertNotNil(heldRead, "the read before the write did not start")
        XCTAssertTrue(clock.sleeps.dropFirst(sleepsBefore).contains(ProfileShieldedAddressReader.timeLimit - 20),
                      "the timer slept the whole limit instead of what remained")
        XCTAssertFalse(clock.sleeps.dropFirst(sleepsBefore).contains(ProfileShieldedAddressReader.timeLimit),
                       "the time limit restarted when the timer task ran")
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
    }

    // MARK: - Only the publisher's own in-time reads decide a rise (Fable's failure matrix, ledger #90)

    func testALateRiseAnswerGivesNoWriteWhateverTicksArriveAndTheNextInTimeReadDoes() async {
        let active = await refused(at: 100, then: [.published])
        // The first timer's read does not answer before its deadline.
        holdCreditsRead = true
        await pass(60)
        XCTAssertNotNil(heldRead, "the timer did not read the credits")
        await pass(ProfileShieldedAddressReader.timeLimit)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsCheck read timedOut"))
        // It answers a rise after the deadline; other screens' refreshes and the foreground tick meanwhile.
        (holdCreditsRead, credits) = (false, 150)
        heldRead?.resume()
        await settle()
        await tick(3)
        XCTAssertEqual(store.executions, [active], "a credits answer after its deadline allowed a write")
        await pass(60)
        XCTAssertEqual(store.executions, [active, active], "the next read in time did not allow the write")
    }

    func testAnOlderReadThatAnswersHigherAfterANewerLowerOneGivesNoWrite() async {
        let active = await refused(at: 100, then: [.published])
        let older = await heldEventRead()
        // A newer read answers less; the older one then answers more.
        await readNow(90)
        credits = 150
        older?.resume()
        await settle()
        XCTAssertEqual(store.executions, [active], "an older read's answer overrode a newer one's")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsCheck read dropped reason=older"), "\(lines)")
        await readNow(150)
        XCTAssertEqual(store.executions, [active, active], "a newer read's rise did not allow the write")
    }

    func testAReadOfTheEarlierRefusalThatAnswersAfterANewRefusalGivesNoWrite() async {
        let active = await refused(at: 100, then: [.refusedCredits, .published])
        let earlier = await heldEventRead()
        XCTAssertNotNil(earlier, "the earlier refusal's read did not start")
        // A newer read answers the rise; the retry is refused again, and the read after that refusal is held.
        store.onExecute = { [unowned self] in self.holdCreditsRead = true }
        await readNow(110)
        store.onExecute = nil
        XCTAssertEqual(store.executions.count, 2)
        XCTAssertNotNil(heldRead, "the read after the second refusal did not start")
        // The earlier refusal's read answers before the second refusal's own read does.
        credits = 200
        earlier?.resume()
        await settle()
        XCTAssertEqual(store.executions.count, 2, "a read started before the refused retry allowed another write")
        (holdCreditsRead, credits) = (false, 110)
        heldRead?.resume()
        await settle()
        XCTAssertEqual(store.executions.count, 2)
        await readNow(200)
        XCTAssertEqual(store.executions, [active, active, active], "a newer rise did not allow the write")
    }

    func testACreditsReadWhoseScopeChangedBeforeItAnsweredIsDroppedAndAReadAfterTheScopeReturnsCounts() async {
        let active = await refused(at: 100, then: [.published])
        // The other identity waits for a username: it writes nothing of its own here.
        usernameIdentity = active.identityId
        let read = await heldEventRead()
        _ = ready(scope(identity: 6))
        await tick()
        credits = 150
        read?.resume()
        await settle()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsCheck read dropped reason=scopeChanged"), "\(lines)")
        _ = ready(active)
        await tick()
        XCTAssertEqual(store.executions, [active], "a read answered in another scope allowed a write")
        await readNow(150)
        XCTAssertEqual(store.executions, [active, active], "a read after the scope came back did not count")
    }

    /// Roman, 2026-12-28 (ledger #64): the baseline is Platform's answer right before the write, never a balance the
    /// app saw earlier.
    func testCreditsThatArrivedBeforeTheWriteAreTheBaselineAndGiveNoExtraWrite() async {
        // The app last saw 100; 150 arrived before the write, still short.
        let active = ready()
        credits = 100
        creditsOnPlatform = 150
        store.outcomes = [.refusedCredits, .refusedCredits]
        await tick()
        XCTAssertEqual(store.executions, [active])
        for _ in 0..<6 { await pass(60) }
        await tick()
        XCTAssertEqual(store.executions, [active], "a short balance that did not rise wrote again")
    }

    func testATopUpBelowAnOlderHigherBalanceTheAppSawStillRetries() async {
        // The app saw 1000 earlier; the credits were spent down to 50 before the write, and a top-up brings 550.
        let active = ready()
        credits = 1_000
        creditsOnPlatform = 50
        store.outcomes = [.refusedCredits, .published]
        await tick()
        XCTAssertEqual(store.executions, [active])
        creditsOnPlatform = 550
        await pass(60)
        XCTAssertEqual(store.executions, [active, active], "a top-up below the older balance gave no retry")
    }

    func testEveryWriteReadsTheCreditsRightBeforeIt() async {
        let active = ready()
        credits = 100
        var readsAtWrite: [Int] = []
        store.onExecute = { [unowned self] in readsAtWrite.append(self.creditsReads) }
        store.outcomes = [.refusedCredits, .published]
        await tick()
        await readNow(150)
        XCTAssertEqual(store.executions, [active, active])
        XCTAssertEqual(readsAtWrite, [1, 4], "a write, the retry included, was not preceded by its own credits read")
    }

    func testNoCreditsAnswerBeforeTheWriteMeansNoWriteAndATryAfterTheShortWait() async {
        let active = ready()
        creditsReadFails = true
        await tick()
        XCTAssertTrue(store.executions.isEmpty, "a write without Platform's answer for the credits")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue creditsReadFailed"), "\(lines)")
        await tick()
        XCTAssertTrue(store.executions.isEmpty, "the failed read was tried again before the short wait")
        creditsReadFails = false
        await pass(60)
        XCTAssertEqual(store.executions, [active], "the attempt was not given back after the failed read")
    }

    func testAFailedCreditsReadBeforeTheWriteIsTriedAtOnceAfterTheStoresScopeChanged() async {
        let active = ready()
        creditsReadFails = true
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        creditsReadFails = false
        store.scope = nil
        store.scope = active
        await tick()
        XCTAssertEqual(store.executions, [active], "a read skipped before the host caught up waited the full 60 s")
    }

    func testACreditsReadBeforeTheWriteThatDoesNotAnswerInTimeWritesNothing() async {
        let active = ready()
        holdCreditsRead = true
        await tick()
        XCTAssertFalse(autoPublisher.isPublishing)
        await pass(ProfileShieldedAddressReader.timeLimit)
        XCTAssertTrue(store.executions.isEmpty, "a write after a read that did not answer in time")
        holdCreditsRead = false
        heldRead?.resume()
        heldRead = nil
        await pass(60)
        XCTAssertEqual(store.executions, [active])
    }

    func testAGrantKeepsItsRetryWhenTheReadBeforeItsWriteFails() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        atRead[creditsReads + 2] = { [unowned self] in self.creditsReadFails = true }
        await readNow(150)
        XCTAssertEqual(store.executions, [active], "a retry wrote without Platform's answer for the credits")
        creditsReadFails = false
        await pass(60)
        XCTAssertEqual(store.executions, [active, active], "the grant was lost with the failed read")
    }

    // MARK: - At most three retries per run (Roman, 2026-12-28)

    /// Rises of the credits until the run's retries are spent; each retry is refused for credits again.
    private func spendTheRetries(_ active: IdentityShieldedScope) async {
        credits = 100
        store.fallback = .refusedCredits
        await tick()
        for _ in 0..<ProfileShieldedAddressAutoPublisher.creditsRetryLimit {
            await readNow((credits ?? 0) + 10)
        }
        XCTAssertEqual(store.executions.filter { $0 == active }.count, 1 + ProfileShieldedAddressAutoPublisher.creditsRetryLimit)
    }

    func testAtMostThreeRetriesARunAndTheMessageStays() async {
        let active = ready()
        await spendTheRetries(active)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsRefusal ended reason=retryLimit"), "\(lines)")
        let reads = creditsReads
        await readNow((credits ?? 0) + 1_000)
        await tick()
        for _ in 0..<6 { await pass(60) }
        XCTAssertEqual(store.executions.count, 4, "a rise after the third refused retry wrote again")
        XCTAssertEqual(creditsReads, reads, "the credits were still read with no retry left")
        XCTAssertTrue(record.hasCreditsMessage(active), "the message ended with the retries")
        // The next run of the app tries again.
        let nextRun = freshPublisher()
        store.fallback = .published
        nextRun.tick()
        await settle()
        XCTAssertEqual(store.executions.count, 5, "the next run did not try again")
    }

    func testTheRetryLimitIsPerIdentityAndNetwork() async {
        let active = ready()
        await spendTheRetries(active)
        for other in [scope(identity: 6), scope(network: .mainnet)] {
            _ = ready(other)
            credits = 100
            await tick()
            await readNow(110)
            XCTAssertEqual(store.executions.filter { $0 == other }.count, 2,
                           "\(other.network): another identity or network had no retry left")
        }
    }

    func testAGrantedAttemptThatSignsNothingIsNotCountedAgainstTheLimit() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .notSent(.notDelivered)]
        store.fallback = .refusedCredits
        await tick()
        await readNow(110)
        await pass(60)
        XCTAssertEqual(store.executions.count, 3)
        for _ in 0..<2 {
            await readNow((credits ?? 0) + 10)
        }
        XCTAssertEqual(store.executions.count, 5, "a write that never left the wallet was counted as a retry")
        await readNow((credits ?? 0) + 10)
        XCTAssertEqual(store.executions.filter { $0 == active }.count, 5)
    }

    func testAZeroBalanceThenATopUpRetries() async {
        let active = ready()
        credits = 0
        store.outcomes = [.refusedCredits, .published]
        await tick()
        await readNow(1_000)
        XCTAssertEqual(store.executions, [active, active], "a top-up from zero gave no retry")
    }

    func testARiseAfterASpendBelowTheBaselineCounts() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        await readNow(40)
        await readNow(90)
        XCTAssertEqual(store.executions, [active, active], "a rise from the lowest credits since gave no retry")
    }

    func testACompletedTopUpOrTheForegroundReadsTheCreditsAtOnce() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        creditsOnPlatform = 150
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        XCTAssertEqual(creditsReads, 4, "the top-up's read and the read right before the retry")
        XCTAssertEqual(store.executions, [active, active], "the credits were not read on the top-up")
        autoPublisher.readCreditsIfARefusalWaits()
        await settle()
        XCTAssertEqual(creditsReads, 4, "the credits were read with no refusal waiting")
    }

    func testARefusalEndsWhenTheScopeIsMarkedOrWipedAndItsReadsStop() async {
        for end in ["marked", "cleared"] {
            let publisher = freshPublisher()
            let active = ready()
            credits = 100
            creditsReads = 0
            store.outcomes = [.refusedCredits, .published]
            publisher.tick()
            await settle()
            if end == "marked" {
                record.recordMark(active)
            } else {
                ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
            }
            publisher.tick()
            await settle()
            XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsRefusal ended reason=\(end)"), end)
            let reads = creditsReads
            clock.pass(60)
            await settle()
            credits = 500
            publisher.tick()
            await settle()
            XCTAssertEqual(creditsReads, reads, "\(end): the credits were still read")
            XCTAssertEqual(store.executions, [active], "\(end): a write after the refusal ended")
            store.reset()
            lines.removeAll()
        }
    }

    func testTheCreditsReadsPauseWhileAnotherScopeIsTheSessionsAndGoOnWhenItComesBack() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        let readsAtRefusal = creditsReads
        _ = ready(scope(identity: 6))
        store.outcomes = [.refused]
        await pass(60)
        XCTAssertEqual(creditsReads, readsAtRefusal, "another scope's refusal was read")
        _ = ready(active)
        credits = 150
        await tick()
        await pass(60)
        XCTAssertEqual(store.executions.filter { $0 == active }.count, 2, "the refusal did not go on when its scope came back")
    }

    func testARiseGivesNoRetryAfterAnUnknownOutcomeOrAnotherRefusal() async {
        for outcome: ProfileShieldedAddressAutomaticOutcome in [.refused, .notConfirmed, .published] {
            let publisher = freshPublisher()
            let active = ready()
            credits = 100
            store.outcomes = [outcome]
            reader.results = [.notKnown]
            publisher.tick()
            await settle()
            await readNow(500, by: publisher)
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions, [active], "\(outcome): a rise led to a second write")
            store.reset()
            credits = nil
        }
    }

    func testARiseSeenInAnotherWalletOrIdentityGivesNoRetry() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        // The same identity on another wallet of the device: its attempt is the run's used one, and the rise seen
        // there is not the refused wallet's.
        let otherWallet = IdentityShieldedScope(walletId: Data(repeating: 2, count: 32), network: active.network,
                                                identityId: active.identityId, identityIndex: 0,
                                                managerInstance: active.managerInstance)
        store.scope = otherWallet
        await readNow(200)
        await pass(60)
        _ = ready(scope(identity: 6))
        await readNow(300)
        await pass(60)
        XCTAssertEqual(store.executions.filter { $0 == active || $0 == otherWallet }, [active])
    }

    func testARiseAfterAWipeOfTheWalletOrTheDeviceGivesNoRetry() async {
        for wipeAll in [false, true] {
            let publisher = freshPublisher()
            let active = ready()
            credits = 100
            store.outcomes = [.refusedCredits, .published]
            publisher.tick()
            await settle()
            let wiper = ProfileShieldedAddressPublishRecord(defaults: defaults)
            if wipeAll { wiper.clearAll() } else { wiper.clear(walletIdHex: active.walletId.hexEncodedString()) }
            await readNow(200, by: publisher)
            XCTAssertEqual(store.executions, [active], "wipeAll=\(wipeAll): a rise after a wipe wrote")
            store.reset()
        }
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsRefusal ended reason=cleared"))
    }

    func testAGrantWaitingWhenTheWalletIsWipedWritesNothing() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        otherWrite = true
        await readNow(200)
        ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
        otherWrite = false
        await tick()
        XCTAssertEqual(store.executions, [active], "a grant from before the wipe wrote after it")
    }

    func testAGrantedAttemptThatSignsNothingKeepsItsGrantAndItsWipeFence() async {
        for found in [ProfileShieldedAddressAutomaticOutcome.notSent(.notDelivered), .alreadyPublished,
                      .anotherAddress] {
            let publisher = freshPublisher()
            let active = ready()
            credits = 100
            store.outcomes = [.refusedCredits, found, .published]
            publisher.tick()
            await settle()
            await readNow(200, by: publisher)
            XCTAssertEqual(store.executions.count, 2, "\(found)")
            ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: active.walletId.hexEncodedString())
            clock.pass(60)
            publisher.tick()
            await settle()
            XCTAssertEqual(store.executions.count, 2, "\(found): a grant from before the wipe wrote after it")
            store.reset()
            credits = nil
        }
    }

    func testAGrantedAttemptNotSentIsTriedAgainWithoutAnotherRise() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .notSent(.notDelivered), .published]
        await tick()
        await readNow(200)
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions, [active, active, active], "a write that never left the wallet used the grant up")
    }

    func testARetryAfterARiseThatIsRefusedForAnotherReasonEndsTheMessage() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .refused]
        await tick()
        XCTAssertTrue(record.hasCreditsMessage(active))
        await readNow(200)
        XCTAssertEqual(store.executions.count, 2)
        XCTAssertFalse(record.hasCreditsMessage(active), "the message still promised a retry after the run's last write")
    }

    func testClosingTheMessageKeepsTheRetryARiseBrings() async {
        let active = ready()
        credits = 100
        store.outcomes = [.refusedCredits, .published]
        await tick()
        record.clearCreditsMessage(active)
        await readNow(200)
        XCTAssertEqual(store.executions, [active, active], "closing the message cancelled the retry")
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
