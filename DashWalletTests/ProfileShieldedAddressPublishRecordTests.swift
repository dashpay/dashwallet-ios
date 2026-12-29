//
//  ProfileShieldedAddressPublishRecordTests.swift
//  DashWalletTests
//
//  The device record of the automatic publish: the mark is set only, the last
//  known publish state is replaced and closed, every key is scoped to one
//  identity of one wallet on one network, and a wipe clears exactly its keys.
//

@testable import dashpay
import XCTest

final class ProfileShieldedAddressPublishRecordTests: XCTestCase {
    private let suite = "ProfileShieldedAddressPublishRecordTests.\(UUID().uuidString)"
    private var defaults = UserDefaults()
    private var publishRecord = ProfileShieldedAddressPublishRecord(defaults: UserDefaults())
    private let manager = NSObject()

    override func setUpWithError() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        publishRecord = ProfileShieldedAddressPublishRecord(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func scope(wallet: Data = Data([0xAB, 0x01]), network: String = "1",
                       identity: Data = Data([0xCD, 0x02])) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: wallet, network: network, identityId: identity, identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    // MARK: - Mark

    func testMarkIsAbsentUntilRecordedThenStaysSet() {
        XCTAssertFalse(publishRecord.isMarked(scope()))
        publishRecord.recordMark(scope())
        XCTAssertTrue(publishRecord.isMarked(scope()))
        publishRecord.recordMark(scope())
        XCTAssertTrue(publishRecord.isMarked(scope()))
    }

    func testMarkKeyIsScopedByNetworkLowercaseWalletAndIdentity() {
        publishRecord.recordMark(scope())
        XCTAssertTrue(defaults.bool(forKey: "profileShieldedAddressPublishMark.v1.1.ab01.cd02"))
    }

    // MARK: - Last known state

    func testLastKnownStateIsAbsentUntilSetThenReplaced() {
        XCTAssertNil(publishRecord.lastKnownState(scope()))
        publishRecord.setLastKnownState(.published, scope: scope())
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .published)
        publishRecord.setLastKnownState(.notPublished, scope: scope())
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .notPublished)
        XCTAssertEqual(defaults.string(forKey: "profileShieldedAddressLastKnownState.v1.1.ab01.cd02"),
                       "notPublished")
    }

    func testStoredStringsAreThePublishedValues() {
        publishRecord.setLastKnownState(.published, scope: scope())
        XCTAssertEqual(defaults.string(forKey: "profileShieldedAddressLastKnownState.v1.1.ab01.cd02"), "published")
    }

    func testUnknownStoredStringReadsAsAbsentNeverPublished() {
        defaults.set("Published", forKey: "profileShieldedAddressLastKnownState.v1.1.ab01.cd02")
        XCTAssertNil(publishRecord.lastKnownState(scope()))
        defaults.set("yes", forKey: "profileShieldedAddressLastKnownState.v1.1.ab01.cd02")
        XCTAssertNil(publishRecord.lastKnownState(scope()))
    }

    // MARK: - Empty ids

    func testEmptyWalletIdNeitherReadsNorWrites() {
        let empty = scope(wallet: Data())
        publishRecord.recordMark(empty)
        publishRecord.setLastKnownState(.published, scope: empty)
        XCTAssertFalse(publishRecord.isMarked(empty))
        XCTAssertNil(publishRecord.lastKnownState(empty))
        XCTAssertTrue(recordKeys().isEmpty)
    }

    func testEmptyIdentityIdNeitherReadsNorWrites() {
        let empty = scope(identity: Data())
        publishRecord.recordMark(empty)
        publishRecord.setLastKnownState(.published, scope: empty)
        XCTAssertFalse(publishRecord.isMarked(empty))
        XCTAssertNil(publishRecord.lastKnownState(empty))
        XCTAssertTrue(recordKeys().isEmpty)
    }

    func testEmptyIdReadsNothingEvenWhenAnUnboundKeyExists() {
        defaults.set(true, forKey: "profileShieldedAddressPublishMark.v1.1..cd02")
        defaults.set("published", forKey: "profileShieldedAddressLastKnownState.v1.1.ab01.")
        XCTAssertFalse(publishRecord.isMarked(scope(wallet: Data())))
        XCTAssertNil(publishRecord.lastKnownState(scope(identity: Data())))
    }

    // MARK: - Scopes never share a key

    func testScopesDifferingInOneSegmentDoNotShare() {
        publishRecord.recordMark(scope())
        publishRecord.setLastKnownState(.published, scope: scope())
        for other in [scope(network: "2"), scope(wallet: Data([0xAB, 0x02])), scope(identity: Data([0xCD, 0x03]))] {
            XCTAssertFalse(publishRecord.isMarked(other))
            XCTAssertNil(publishRecord.lastKnownState(other))
        }
    }

    func testManagerInstanceIsNotPartOfTheScope() {
        publishRecord.recordMark(scope())
        let other = NSObject()
        let sameIdentity = IdentityShieldedScope(walletId: Data([0xAB, 0x01]), network: "1",
                                                 identityId: Data([0xCD, 0x02]), identityIndex: 3,
                                                 managerInstance: ObjectIdentifier(other))
        XCTAssertTrue(publishRecord.isMarked(sameIdentity))
    }

    // MARK: - Clear

    func testClearWalletRemovesEveryBaseOfThatWalletOnEveryNetworkOnly() {
        let walletA = Data([0xAB, 0x01]), walletB = Data([0xAB, 0x02])
        for wallet in [walletA, walletB] {
            for network in ["1", "2"] {
                // The message before the mark: a marked scope takes none.
                publishRecord.setCreditsMessage(scope(wallet: wallet, network: network),
                                                since: publishRecord.ticket(scope(wallet: wallet, network: network)))
                publishRecord.recordMark(scope(wallet: wallet, network: network))
                publishRecord.setLastKnownState(.published, scope: scope(wallet: wallet, network: network))
            }
        }
        defaults.set("kept", forKey: "unrelated.ab01")

        publishRecord.clear(walletIdHex: "AB01")

        for network in ["1", "2"] {
            XCTAssertFalse(publishRecord.isMarked(scope(wallet: walletA, network: network)))
            XCTAssertNil(publishRecord.lastKnownState(scope(wallet: walletA, network: network)))
            XCTAssertFalse(publishRecord.hasCreditsMessage(scope(wallet: walletA, network: network)))
            XCTAssertTrue(publishRecord.isMarked(scope(wallet: walletB, network: network)))
            XCTAssertEqual(publishRecord.lastKnownState(scope(wallet: walletB, network: network)), .published)
            XCTAssertTrue(publishRecord.hasCreditsMessage(scope(wallet: walletB, network: network)))
        }
        XCTAssertEqual(defaults.string(forKey: "unrelated.ab01"), "kept")
    }

    func testClearWithEmptyWalletIdRemovesNothing() {
        publishRecord.recordMark(scope())
        publishRecord.clear(walletIdHex: "")
        XCTAssertTrue(publishRecord.isMarked(scope()))
    }

    func testClearWalletDoesNotMatchAWalletWhoseIdOnlyStartsTheSame() {
        publishRecord.recordMark(scope(wallet: Data([0xAB, 0x01, 0x02])))
        publishRecord.clear(walletIdHex: "ab01")
        XCTAssertTrue(publishRecord.isMarked(scope(wallet: Data([0xAB, 0x01, 0x02]))))
    }

    func testClearAllRemovesEveryRecordKeyAndNothingElse() {
        publishRecord.recordMark(scope())
        publishRecord.setLastKnownState(.notPublished, scope: scope(wallet: Data([0x01]), network: "2"))
        publishRecord.setCreditsMessage(scope(wallet: Data([0x02])), since: publishRecord.ticket(scope(wallet: Data([0x02]))))
        XCTAssertEqual(recordKeys().count, 3)
        defaults.set(true, forKey: "profileShieldedAddressPublishMarkOther")
        defaults.set("kept", forKey: "unrelated")

        publishRecord.clearAll()

        XCTAssertTrue(recordKeys().isEmpty)
        XCTAssertTrue(defaults.bool(forKey: "profileShieldedAddressPublishMarkOther"))
        XCTAssertEqual(defaults.string(forKey: "unrelated"), "kept")
    }

    // MARK: - Writes fenced by the clears since their operation started

    func testAWriteWhoseTicketIsOlderThanAClearAllWritesNothing() {
        let ticket = publishRecord.ticket(scope())
        ProfileShieldedAddressPublishRecord(defaults: defaults).clearAll()
        publishRecord.recordMark(scope(), since: ticket)
        publishRecord.setLastKnownState(.published, scope: scope(), since: ticket)
        publishRecord.setCreditsMessage(scope(), since: ticket)
        XCTAssertTrue(recordKeys().isEmpty, "a wipe after the operation started: nothing is written back")
    }

    func testAWriteWhoseTicketIsOlderThanItsWalletsClearWritesNothing() {
        let ticket = publishRecord.ticket(scope())
        ProfileShieldedAddressPublishRecord(defaults: defaults).clear(walletIdHex: "AB01")
        publishRecord.recordMark(scope(), since: ticket)
        publishRecord.setLastKnownState(.published, scope: scope(), since: ticket)
        publishRecord.setCreditsMessage(scope(), since: ticket)
        XCTAssertTrue(recordKeys().isEmpty, "the wallet was deleted after the operation started")
    }

    func testACreditsMessageClearWhoseTicketIsOlderThanAWipeKeepsTheMessageSetSince() {
        for clear in [{ (r: ProfileShieldedAddressPublishRecord) in r.clearAll() },
                      { (r: ProfileShieldedAddressPublishRecord) in r.clear(walletIdHex: "AB01") }] {
            let ticket = publishRecord.ticket(scope())
            clear(ProfileShieldedAddressPublishRecord(defaults: defaults))
            publishRecord.setCreditsMessage(scope(), since: publishRecord.ticket(scope()))
            publishRecord.clearCreditsMessage(scope(), since: ticket)
            XCTAssertTrue(publishRecord.hasCreditsMessage(scope()), "a wipe after the reading started: it ends nothing")
            publishRecord.clearCreditsMessage(scope(), since: publishRecord.ticket(scope()))
            XCTAssertFalse(publishRecord.hasCreditsMessage(scope()), "a ticket taken after the wipe clears")
        }
    }

    func testAClearOfAnotherWalletKeepsTheWrite() {
        let ticket = publishRecord.ticket(scope())
        publishRecord.clear(walletIdHex: "01")
        publishRecord.setCreditsMessage(scope(), since: ticket)
        publishRecord.recordMark(scope(), since: ticket)
        publishRecord.setLastKnownState(.published, scope: scope(), since: ticket)
        XCTAssertTrue(publishRecord.isMarked(scope()))
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .published)
        XCTAssertTrue(publishRecord.hasCreditsMessage(scope()))
    }

    func testAReadingThatAWriteOfThisDeviceCrossedRecordsNoState() {
        publishRecord.setLastKnownState(.published, scope: scope())
        let crossed = publishRecord.ticket(scope())
        ProfileShieldedAddressPublishRecord(defaults: defaults).profileWriteEnded(scope())
        publishRecord.setLastKnownState(.notPublished, scope: scope(), since: crossed)
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .published, "a reading from before the write recorded")

        let after = publishRecord.ticket(scope())
        publishRecord.setLastKnownState(.notPublished, scope: scope(), since: after)
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .notPublished, "the reading after the write records")
    }

    func testAWriteOfAnotherScopeDoesNotFenceTheState() {
        let ticket = publishRecord.ticket(scope())
        publishRecord.profileWriteEnded(scope(identity: Data([0xCD, 0x03])))
        publishRecord.profileWriteEnded(scope(network: "2"))
        publishRecord.setLastKnownState(.published, scope: scope(), since: ticket)
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .published)
    }

    func testReadingsNoWriteCrossedRecordInTheOrderTheyEnd() {
        for (first, second) in [(ProfileShieldedAddressPublishState.published, ProfileShieldedAddressPublishState.notPublished),
                                (.notPublished, .published)] {
            let a = publishRecord.ticket(scope()), b = publishRecord.ticket(scope())
            publishRecord.setLastKnownState(first, scope: scope(), since: b)
            publishRecord.setLastKnownState(second, scope: scope(), since: a)
            XCTAssertEqual(publishRecord.lastKnownState(scope()), second, "the last reading to end wins")
        }
    }

    func testACrossedReadingStillSetsTheMarkAndEndsTheCreditsMessage() {
        let crossed = publishRecord.ticket(scope())
        publishRecord.setCreditsMessage(scope(), since: crossed)
        publishRecord.profileWriteEnded(scope())
        publishRecord.recordMark(scope(), since: crossed)
        publishRecord.clearCreditsMessage(scope())
        XCTAssertTrue(publishRecord.isMarked(scope()), "the mark is true of any proved reading")
        XCTAssertFalse(publishRecord.hasCreditsMessage(scope()))
    }

    func testAMarkedScopeTakesNoCreditsMessage() {
        // A refusal that ends after a reading marked the scope, and the reverse order: both end marked, no message.
        let refusal = publishRecord.ticket(scope())
        publishRecord.recordMark(scope(), since: publishRecord.ticket(scope()))
        publishRecord.setCreditsMessage(scope(), since: refusal)
        XCTAssertFalse(publishRecord.hasCreditsMessage(scope()))

        let other = scope(identity: Data([0xCD, 0x04]))
        publishRecord.setCreditsMessage(other, since: publishRecord.ticket(other))
        publishRecord.recordMark(other, since: publishRecord.ticket(other))
        publishRecord.clearCreditsMessage(other)
        XCTAssertTrue(publishRecord.isMarked(other))
        XCTAssertFalse(publishRecord.hasCreditsMessage(other))
    }

    func testATicketTakenAfterTheClearWrites() {
        publishRecord.clearAll()
        publishRecord.clear(walletIdHex: "ab01")
        let ticket = publishRecord.ticket(scope())
        publishRecord.recordMark(scope(), since: ticket)
        XCTAssertTrue(publishRecord.isMarked(scope()))
    }

    func testAClearInAnotherDefaultsDoesNotFenceTheWrite() throws {
        let otherSuite = suite + ".other"
        let other = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        defer { other.removePersistentDomain(forName: otherSuite) }
        let ticket = publishRecord.ticket(scope())
        ProfileShieldedAddressPublishRecord(defaults: other).clearAll()
        publishRecord.recordMark(scope(), since: ticket)
        XCTAssertTrue(publishRecord.isMarked(scope()))
    }

    // MARK: - Change announcement

    func testEachChangeOfTheLastKnownStateAndEachClearIsAnnounced() {
        let name = ProfileShieldedAddressPublishRecord.didChangeNotification
        for change in [{ self.publishRecord.setLastKnownState(.published, scope: self.scope()) },
                       { self.publishRecord.setLastKnownState(.notPublished, scope: self.scope(),
                                                             since: self.publishRecord.ticket(self.scope())) },
                       { self.publishRecord.clear(walletIdHex: "ab01") },
                       { self.publishRecord.clearAll() }] {
            let announced = expectation(forNotification: name, object: defaults)
            change()
            wait(for: [announced], timeout: 1)
        }
    }

    func testAFencedWriteThatWritesNothingIsNotAnnounced() {
        let ticket = publishRecord.ticket(scope())
        publishRecord.clearAll()
        let announced = expectation(forNotification: ProfileShieldedAddressPublishRecord.didChangeNotification,
                                    object: defaults)
        announced.isInverted = true
        publishRecord.setLastKnownState(.published, scope: scope(), since: ticket)
        wait(for: [announced], timeout: 0.2)
    }

    // MARK: - The ticket follows the scope's state and mark

    /// How many times the record announced a change while `body` ran.
    private func announcements(_ body: () -> Void) -> Int {
        var count = 0
        let observer = NotificationCenter.default.addObserver(
            forName: ProfileShieldedAddressPublishRecord.didChangeNotification, object: defaults, queue: nil
        ) { _ in count += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }
        body()
        return count
    }

    func testEachChangeOfTheScopesStateOrMarkMovesItsTicketAndIsAnnounced() {
        let changes: [(String, () -> Void)] = [
            ("state", { self.publishRecord.setLastKnownState(.notPublished, scope: self.scope()) }),
            ("mark alone", { self.publishRecord.recordMark(self.scope()) }),
            ("another state", { self.publishRecord.setLastKnownState(.published, scope: self.scope(),
                                                                   since: self.publishRecord.ticket(self.scope())) }),
        ]
        for (name, change) in changes {
            let before = publishRecord.ticket(scope())
            XCTAssertEqual(announcements(change), 1, name)
            XCTAssertNotEqual(publishRecord.ticket(scope()), before, "\(name): the ticket did not move")
        }
    }

    func testAWriteThatChangesNoValueOfTheScopeKeepsItsTicketAndIsNotAnnounced() {
        publishRecord.recordMark(scope())
        publishRecord.setLastKnownState(.published, scope: scope())
        let before = publishRecord.ticket(scope())
        let count = announcements {
            publishRecord.recordMark(scope())
            publishRecord.setLastKnownState(.published, scope: scope())
            _ = publishRecord.recordReading(.published, marks: true, scope: scope(), since: before)
        }
        XCTAssertEqual(count, 0)
        XCTAssertEqual(publishRecord.ticket(scope()), before)
    }

    func testTheCreditsMessageAndAnotherScopesChangesKeepTheTicket() {
        let before = publishRecord.ticket(scope())
        publishRecord.setCreditsMessage(scope(), since: before)
        publishRecord.clearCreditsMessage(scope())
        publishRecord.setLastKnownState(.published, scope: scope(identity: Data([0xCD, 0x03])))
        publishRecord.recordMark(scope(network: "2"))
        publishRecord.recordMark(scope(wallet: Data([0x01])))
        XCTAssertEqual(publishRecord.ticket(scope()), before)
    }

    func testARecordedReadingWritesTheMarkTheCreditsMessagesEndAndTheStateWithOneAnnouncement() {
        publishRecord.setCreditsMessage(scope(), since: publishRecord.ticket(scope()))
        let start = publishRecord.ticket(scope())
        var returned = start
        let count = announcements {
            returned = publishRecord.recordReading(.published, marks: true, scope: scope(), since: start)
        }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(publishRecord.isMarked(scope()))
        XCTAssertFalse(publishRecord.hasCreditsMessage(scope()))
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .published)
        XCTAssertEqual(returned, publishRecord.ticket(scope()), "nothing crossed: current after its own write")
        XCTAssertNotEqual(returned, start)

        _ = publishRecord.recordReading(.notPublished, marks: false, scope: scope(), since: publishRecord.ticket(scope()))
        XCTAssertTrue(publishRecord.isMarked(scope()), "a reading that does not mark never unsets the mark")
        XCTAssertEqual(publishRecord.lastKnownState(scope()), .notPublished)
    }

    func testARecordedReadingSomethingCrossedIsCurrentOnlyForItsStartTicket() {
        let crossings: [(String, () -> Void)] = [
            ("another reading's state", { self.publishRecord.setLastKnownState(.notPublished, scope: self.scope()) }),
            ("another reading's mark", { self.publishRecord.recordMark(self.scope()) }),
            ("an ended profile write", { self.publishRecord.profileWriteEnded(self.scope()) }),
            ("a wallet wipe", { self.publishRecord.clear(walletIdHex: "ab01") }),
            ("a full wipe", { self.publishRecord.clearAll() }),
        ]
        for (name, crossing) in crossings {
            publishRecord.clearAll()
            let start = publishRecord.ticket(scope())
            crossing()
            let returned = publishRecord.recordReading(.published, marks: true, scope: scope(), since: start)
            XCTAssertEqual(returned, start, name)
            XCTAssertNotEqual(returned, publishRecord.ticket(scope()), "\(name): the crossing is not seen")
        }
    }

    func testARecordedReadingOfAScopeWithoutKeysWritesNothingAndKeepsItsTicket() {
        let empty = scope(wallet: Data(), identity: Data())
        let start = publishRecord.ticket(empty)
        XCTAssertEqual(publishRecord.recordReading(.published, marks: true, scope: empty, since: start), start)
        XCTAssertEqual(publishRecord.ticket(empty), start)
        XCTAssertTrue(recordKeys().isEmpty)
    }

    private func recordKeys() -> [String] {
        defaults.dictionaryRepresentation().keys.filter {
            $0.hasPrefix("profileShieldedAddressPublishMark.v1.")
                || $0.hasPrefix("profileShieldedAddressLastKnownState.v1.")
                || $0.hasPrefix("profileShieldedAddressCreditsMessage.v1.")
        }
    }

    func testATicketIsCurrentUntilTheRecordOrItsWalletIsCleared() {
        let a = scope()
        let ticket = publishRecord.ticket(a)
        XCTAssertTrue(publishRecord.isCurrent(ticket, walletId: a.walletId))
        publishRecord.clear(walletIdHex: "0e0f")
        XCTAssertTrue(publishRecord.isCurrent(ticket, walletId: a.walletId), "another wallet's clear voided the ticket")
        publishRecord.clear(walletIdHex: a.walletId.hexEncodedString())
        XCTAssertFalse(publishRecord.isCurrent(ticket, walletId: a.walletId))
        let next = publishRecord.ticket(a)
        publishRecord.clearAll()
        XCTAssertFalse(publishRecord.isCurrent(next, walletId: a.walletId))
    }
}
