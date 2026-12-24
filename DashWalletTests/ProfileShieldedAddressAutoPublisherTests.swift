//
//  ProfileShieldedAddressAutoPublisherTests.swift
//  DashWalletTests
//
//  The session auto-publisher: one attempt per identity and network for the
//  run of the app, the outcome rule, the 60-second re-reads and its log lines.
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
        var scope: IdentityShieldedScope?
        var isProfileOpen = false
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

    func testTheStoreIsGivenTheAdmissionOfTheDevicesMarkAndTheHoldersMark() async {
        let active = ready()
        store.hold = true
        await tick()
        record.recordMark(active)
        store.release()
        await settle()
        XCTAssertEqual(store.admissions, [nil, .marked], "the write was not given the mark recorded while it ran")

        let other = ready(scope(identity: 6))
        store.reset()
        store.scopeState = .unconfirmed(target: .own)
        store.hold = false
        await tick()
        XCTAssertTrue(store.executions.isEmpty, "the table did not wait on the holder's mark")
        XCTAssertEqual(lines.last, "AUTO-PUBLISH waiting reason=unconfirmedMark")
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

    func testAPendingCreditsMessageIsDroppedWhenAWipeClearsItsMark() async {
        let publisher = freshPublisher()
        _ = ready()
        store.outcomes = [.refusedCredits]
        publisher.tick()
        await settle()
        XCTAssertTrue(publisher.isCreditsMessagePending)
        store.scope = nil
        record.clearAll()
        publisher.tick()
        await settle()
        XCTAssertFalse(publisher.isCreditsMessagePending, "a wiped wallet's credits message stayed pending")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsMessage dropped reason=markCleared"), "\(lines)")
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
        store.isProfileOpen = true
        await tick()
        store.isProfileOpen = false
        otherWrite = true
        await tick()
        otherWrite = false
        store.scopeState = .writing(.holder(.publish))
        await tick()
        store.scopeState = .writing(.automatic)
        await tick()
        store.scopeState = .unconfirmed(target: .own)
        await tick()
        XCTAssertTrue(store.executions.isEmpty)
        store.scopeState = .idle
        await tick()
        XCTAssertEqual(store.executions, [active])
        XCTAssertEqual(Array(lines.prefix(5)), [
            "AUTO-PUBLISH waiting reason=noUsername", "AUTO-PUBLISH waiting reason=notReady",
            "AUTO-PUBLISH waiting reason=profileOpen", "AUTO-PUBLISH waiting reason=anotherWrite",
            "AUTO-PUBLISH waiting reason=unconfirmedMark",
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

    func testAScopeChangedStopIsSkippedAndGivesTheAttemptBack() async {
        _ = ready()
        store.outcomes = [.notSent(.scopeChanged)]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH skipped reason=scopeChanged"))
        await tick()
        XCTAssertEqual(store.executions.count, 2)
    }

    // MARK: - Failed reads wait 60 s

    func testAFailedReadWaitsSixtySecondsWhateverTicksArriveAndUsesNoAttempt() async {
        _ = ready()
        store.outcomes = [.notSent(.readFailed), .notSent(.unsupported)]
        await tick()
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue readFailed"))
        await tick(5)
        await pass(30)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        await pass(30)
        XCTAssertEqual(store.executions.count, 2, "the 60 s timer ticks by itself")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH waiting reason=retryNotDue unsupported"))
        await pass(60)
        XCTAssertEqual(store.executions.count, 3)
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
            .notSent(.profileOpen),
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

    func testACreditsRefusalRecordsTheMarkAndOnePendingMessageAndNeverRetries() async {
        let active = ready()
        store.outcomes = [.refusedCredits]
        await tick()
        XCTAssertTrue(record.isMarked(active))
        XCTAssertTrue(autoPublisher.isCreditsMessagePending)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH refused kind=credits"))
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertTrue(reader.reads.isEmpty)
        autoPublisher.creditsMessageShown(for: ProfileShieldedAddressScopeKey(scope(identity: 6)))
        XCTAssertTrue(autoPublisher.isCreditsMessagePending, "OK on another identity's message clears nothing here")
        autoPublisher.creditsMessageShown(for: ProfileShieldedAddressScopeKey(active))
        XCTAssertFalse(autoPublisher.isCreditsMessagePending)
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
    }

    func testTheCreditsMessageIsDueOnlyForTheWalletNetworkAndIdentityItWasRefusedFor() async {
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
            XCTAssertTrue(publisher.isCreditsMessageDue)
            store.scope = next
            XCTAssertFalse(publisher.isCreditsMessageDue, "the message was due for \(String(describing: next))")
            publisher.tick()
            await settle()
            XCTAssertFalse(publisher.isCreditsMessagePending)
            XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsMessage dropped reason=scopeChanged"), "\(lines)")
            store.scope = active
            XCTAssertFalse(publisher.isCreditsMessageDue, "a dropped message came back with its scope")
            store.reset()
            lines.removeAll()
        }
    }

    func testTheCreditsMessageWaitsWhileThereIsNoScopeAndIsDueAgainWhenItsScopeComesBack() async {
        let publisher = freshPublisher()
        let active = ready()
        store.outcomes = [.refusedCredits]
        publisher.tick()
        await settle()
        XCTAssertTrue(publisher.isCreditsMessageDue)
        store.scope = nil
        publisher.tick()
        await settle()
        XCTAssertTrue(publisher.isCreditsMessagePending, "a scope reset is not another scope: \(lines)")
        XCTAssertFalse(publisher.isCreditsMessageDue, "not shown while there is no scope")
        XCTAssertFalse(lines.contains("AUTO-PUBLISH creditsMessage dropped reason=scopeChanged"), "\(lines)")
        store.scope = active
        publisher.tick()
        await settle()
        XCTAssertTrue(publisher.isCreditsMessageDue, "the scope came back: the message is due again")
        store.scope = scope(identity: 6)
        publisher.tick()
        await settle()
        XCTAssertFalse(publisher.isCreditsMessagePending, "another scope drops it")
    }

    func testAnotherRefusalUsesTheAttemptWithNoMarkAndNoReadBack() async {
        let active = ready()
        store.outcomes = [.refused]
        await tick()
        await pass(60)
        await tick()
        XCTAssertEqual(store.executions.count, 1)
        XCTAssertFalse(record.isMarked(active))
        XCTAssertFalse(autoPublisher.isCreditsMessagePending)
        XCTAssertTrue(reader.reads.isEmpty)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH refused kind=other"))
        XCTAssertEqual(lines.last, "AUTO-PUBLISH skipped reason=attemptUsed")
    }

    func testAnUnknownOutcomeIsOnlyReadBackEverySixtySecondsUntilItShowsTheAddress() async {
        let active = ready()
        store.outcomes = [.notConfirmed]
        reader.results = [.reading(ShieldedAddressReading(address: .none, profileExists: true, hasOtherFields: true)),
                          .notKnown, .reading(ShieldedAddressReading(address: .own, profileExists: true,
                                                                     hasOtherFields: true))]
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
        store.outcomes = [.notSent(.profileOpen)]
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
