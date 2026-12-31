//
//  Created by Roman Chornyi
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

#if DASHPAY
@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class StubLookup: UsernameLookup {
    var found: [UsernameSearch.Found] = []
    var owner: Data?
    var searchError: Error?
    var resolveError: Error?
    private(set) var searches: [(prefix: String, limit: UInt32)] = []
    private(set) var resolves: [String] = []
    /// Searches of these prefixes wait for `release`.
    var held: Set<String> = []
    private var waiting: [String: CheckedContinuation<Void, Never>] = [:]

    func release(_ prefix: String) {
        held.remove(prefix)
        waiting.removeValue(forKey: prefix)?.resume()
    }

    func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found] {
        searches.append((prefix, limit))
        let answer = found
        if held.contains(prefix) { await withCheckedContinuation { waiting[prefix] = $0 } }
        if let searchError { throw searchError }
        return answer
    }

    func resolveUsername(_ username: String) async throws -> Data? {
        resolves.append(username)
        if let resolveError { throw resolveError }
        return owner
    }
}

/// The pause passes at once; the deadline waits until the test fires it.
@MainActor
private final class ManualSleep {
    private var deadlines: [CheckedContinuation<Void, Never>] = []
    private(set) var pauses = 0
    var holdsPauses = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func endPauses() {
        held.forEach { $0.resume() }
        held = []
    }

    func sleep(_ seconds: TimeInterval) async {
        guard seconds == 30 else {
            XCTAssertEqual(seconds, 0.3)
            pauses += 1
            if holdsPauses { await withCheckedContinuation { held.append($0) } }
            return
        }
        await withCheckedContinuation { deadlines.append($0) }
    }

    func fireDeadlines() {
        deadlines.forEach { $0.resume() }
        deadlines = []
    }
}

/// pay-any-username AC-01, AC-02: the threshold, the pause, the exact name first, stale answers dropped, and a
/// failed search never read as «nobody».
@MainActor
final class UsernameSearchTests: XCTestCase {
    private struct Fixture {
        let lookup: StubLookup
        let sleep: ManualSleep
        let search: UsernameSearch
    }

    private let own = Data(repeating: 0xA1, count: 32)

    private func makeFixture(normalize: @escaping @MainActor (String) -> String? = { $0.lowercased() }) -> Fixture {
        let lookup = StubLookup()
        let sleep = ManualSleep()
        let search = UsernameSearch(lookup: lookup, ownIdentityId: { [own] in own },
                                    normalize: normalize, sleep: { await sleep.sleep($0) })
        return Fixture(lookup: lookup, sleep: sleep, search: search)
    }

    private func id(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

    private func found(_ byte: UInt8, _ name: String) -> UsernameSearch.Found {
        UsernameSearch.Found(identityId: id(byte), username: name + ".dash")
    }

    private func spin(until condition: () -> Bool) async {
        for _ in 0 ..< 500 where !condition() { await Task.yield() }
    }

    private func settle(_ f: Fixture) async {
        await spin { f.search.state != .searching }
    }

    func testFewerThanThreeCharactersAsksNothing() async {
        let f = makeFixture()
        for text in ["", "a", "al", "  al  ", "al.dash"] {
            f.search.update(text: text)
            XCTAssertEqual(f.search.state, .idle, text)
        }
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertTrue(f.lookup.searches.isEmpty)
        XCTAssertTrue(f.lookup.resolves.isEmpty)
    }

    func testThreeCharactersSearchOnceAfterThePauseWithOneMoreThanAPage() async {
        let f = makeFixture()
        f.lookup.found = [found(1, "alice"), found(2, "alicia")]
        f.search.update(text: " Ali ")
        XCTAssertEqual(f.search.state, .searching)
        await settle(f)
        XCTAssertEqual(f.search.state, .results([found(1, "alice"), found(2, "alicia")], hasMore: false))
        XCTAssertEqual(f.sleep.pauses, 1)
        XCTAssertEqual(f.lookup.searches.map(\.prefix), ["Ali"])
        XCTAssertEqual(f.lookup.searches.map(\.limit), [21])
        XCTAssertEqual(f.lookup.resolves, ["Ali"])
    }

    func testTheExactNameLeadsThePage() async {
        let f = makeFixture()
        f.lookup.found = [found(2, "bobby"), found(1, "bob")]
        f.lookup.owner = id(1)
        f.search.update(text: "bob")
        await settle(f)
        XCTAssertEqual(f.search.state, .results([found(1, "bob"), found(2, "bobby")], hasMore: false))
    }

    func testTheExactNameLeadsAlsoWhenItIsBeyondTheShownPage() async {
        let f = makeFixture()
        let others = (1 ... 20).map { found(UInt8($0), "user\($0)") }
        let exact = found(21, "user")
        f.lookup.found = others + [exact]
        f.lookup.owner = id(21)
        f.search.update(text: "user")
        await settle(f)
        XCTAssertEqual(f.search.state, .results([exact] + others, hasMore: true))
    }

    func testMoreIsCountedBeforeTheOwnNameIsRemoved() async {
        let f = makeFixture()
        f.lookup.found = [UsernameSearch.Found(identityId: own, username: "user0.dash")]
            + (1 ... 20).map { found(UInt8($0), "user\($0)") }
        f.search.update(text: "user")
        await settle(f)
        guard case .results(let rows, let hasMore) = f.search.state else { return XCTFail("\(f.search.state)") }
        XCTAssertTrue(hasMore)
        XCTAssertEqual(rows.count, 19, "one page of 20, without the payer's own name")
        XCTAssertFalse(rows.contains { $0.identityId == own })
    }

    func testNobodyButThePayerIsNobodyFound() async {
        let f = makeFixture()
        f.lookup.found = [UsernameSearch.Found(identityId: own, username: "mine.dash")]
        f.lookup.owner = own
        f.search.update(text: "mine")
        await settle(f)
        XCTAssertEqual(f.search.state, .empty)
    }

    func testEitherRequestFailingIsAFailedSearchAndTryAgainAsksAgain() async {
        for failing in ["search", "resolve"] {
            let f = makeFixture()
            f.lookup.found = [found(1, "alice")]
            f.lookup.searchError = failing == "search" ? PlatformWalletError.unknown("offline") : nil
            f.lookup.resolveError = failing == "resolve" ? PlatformWalletError.unknown("offline") : nil
            f.search.update(text: "ali")
            await settle(f)
            XCTAssertEqual(f.search.state, .failed, failing)

            f.lookup.searchError = nil
            f.lookup.resolveError = nil
            f.search.retry()
            XCTAssertEqual(f.search.state, .searching, failing)
            await settle(f)
            XCTAssertEqual(f.search.state, .results([found(1, "alice")], hasMore: false), failing)
            XCTAssertEqual(f.sleep.pauses, 1, "Try again does not wait")
        }
    }

    func testAnUnansweredSearchFailsAtTheDeadlineAndItsLateAnswerIsDropped() async {
        let f = makeFixture()
        f.lookup.found = [found(1, "alice")]
        f.lookup.held = ["ali"]
        f.search.update(text: "ali")
        await spin { !f.lookup.searches.isEmpty }
        for _ in 0 ..< 50 { await Task.yield() }
        f.sleep.fireDeadlines()
        await settle(f)
        XCTAssertEqual(f.search.state, .failed)
        f.lookup.release("ali")
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(f.search.state, .failed)
    }

    func testAnAnswerForAnEarlierTextIsNeverShown() async {
        let f = makeFixture()
        f.lookup.found = [found(1, "alice")]
        f.lookup.held = ["ali"]
        f.search.update(text: "ali")
        await spin { !f.lookup.searches.isEmpty }
        f.lookup.found = [found(2, "bobby")]
        f.search.update(text: "bob")
        await settle(f)
        f.lookup.release("ali")
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(f.search.state, .results([found(2, "bobby")], hasMore: false))

        f.search.update(text: "bo")
        XCTAssertEqual(f.search.state, .idle)
    }

    func testTheSameTextAfterTrimmingIsNotSearchedAgain() async {
        let f = makeFixture()
        f.lookup.found = [found(1, "alice")]
        f.search.update(text: "ali")
        await settle(f)
        f.search.update(text: "ali ")
        XCTAssertEqual(f.search.state, .results([found(1, "alice")], hasMore: false))
        XCTAssertEqual(f.lookup.searches.count, 1)
    }

    func testTheLogLineNamesNoTypedTextNameOrIdentity() async {
        let capture = CapturingLogger(marker: "Username search")
        DDLog.add(capture, with: .all)
        let f = makeFixture()
        f.lookup.found = [found(1, "zzsecret")]
        f.search.update(text: "zzsec")
        await settle(f)
        f.lookup.searchError = PlatformWalletError.unknown("zzsec failed")
        f.search.retry()
        await settle(f)
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts.count, 4, "one line per search sent, one per outcome: \(capture.texts)")
        let hex = id(1).map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(capture.texts.contains { $0.contains("zzsec") || $0.contains(hex) }, "\(capture.texts)")
    }
    /// AC-01, §6.1: the exact name is shown as registered, not as typed.
    func testTheExactNameIsTheRegisteredOneNotTheTypedText() async {
        let f = makeFixture(normalize: { $0.lowercased().replacingOccurrences(of: "1", with: "l") })
        f.lookup.found = [found(1, "alice")]
        f.lookup.owner = id(1)
        f.search.update(text: "a1ice")
        await settle(f)
        XCTAssertEqual(f.search.state, .results([found(1, "alice")], hasMore: false))
    }

    func testAnOwnerWithNoSuchNameIsAFailedSearchNotAnInventedRow() async {
        let f = makeFixture()
        f.lookup.owner = id(1)
        f.search.update(text: "bob")
        await settle(f)
        XCTAssertEqual(f.search.state, .failed)
    }

    /// AC-08: a scanned code's name is the spelling the identity registered, read by the prefix search.
    func testTheRegisteredNameOfAScannedCodeComesFromTheNameSearch() async throws {
        let lookup = StubLookup()
        lookup.found = [found(2, "alice1"), found(1, "alice")]
        let normalize: (String) -> String? = { $0.lowercased().replacingOccurrences(of: "1", with: "l") }

        let name = try await UsernameSearch.registeredName(
            for: "A1ice.dash", of: id(1), lookup: lookup, normalize: normalize)
        let other = try await UsernameSearch.registeredName(
            for: "a1ice", of: id(3), lookup: lookup, normalize: normalize)

        XCTAssertEqual(name, "alice.dash")
        XCTAssertNil(other)
        XCTAssertEqual(lookup.searches.map(\.prefix), ["A1ice", "a1ice"])
    }

    /// §6: one line per search sent, also for one whose text changed meanwhile, which logs no failure of its own.
    func testASupersededSearchLogsThatItWasAndNoFailure() async {
        let capture = CapturingLogger(marker: "Username search")
        DDLog.add(capture, with: .all)
        let f = makeFixture()
        f.lookup.held = ["ali"]
        f.lookup.searchError = PlatformWalletError.unknown("offline")
        f.search.update(text: "ali")
        await spin { !f.lookup.searches.isEmpty }
        f.lookup.searchError = nil
        f.search.update(text: "bob")
        await settle(f)
        f.lookup.searchError = PlatformWalletError.unknown("offline")
        f.lookup.release("ali")
        for _ in 0 ..< 200 { await Task.yield() }
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts.filter { $0.contains("superseded") }.count, 1, "\(capture.texts)")
        XCTAssertFalse(capture.texts.contains { $0.contains("failed") }, "\(capture.texts)")
    }

    /// AC-01: typing with pauses under 300 ms sends one search, after the last pause.
    func testTypingWithinThePauseSearchesOnce() async {
        let f = makeFixture()
        f.sleep.holdsPauses = true
        for text in ["ali", "alic", "alice"] {
            f.search.update(text: text)
            for _ in 0 ..< 50 { await Task.yield() }
        }
        XCTAssertTrue(f.lookup.searches.isEmpty)
        f.sleep.endPauses()
        await settle(f)
        XCTAssertEqual(f.lookup.searches.map(\.prefix), ["alice"])
        XCTAssertEqual(f.lookup.resolves, ["alice"])
    }
}
#endif
