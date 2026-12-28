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

@testable import dashpay
import SwiftDashSDK
import XCTest

#if DASHPAY
/// MO-1237 AC-3: a contact's profile read fresh on opening shows over the cached one, for the wallet, network and
/// identity it was read under, until the cached profile is at least as recent; a failed or late read changes nothing.
@MainActor
final class ContactProfileRefresherTests: XCTestCase {
    @MainActor
    private final class Fetching: ContactProfileFetching {
        var answer: Result<DashPayProfile?, Error> = .success(nil)
        /// Runs while the read is in flight, before it answers.
        var whileReading: (() -> Void)?
        /// The next read waits for `release()` before it answers.
        var holdNext = false
        private(set) var reads: [Data] = []
        private var held: CheckedContinuation<Void, Never>?

        var isHeld: Bool { held != nil }

        func release() {
            held?.resume()
            held = nil
        }

        func fetchProfile(identityId: Data) async throws -> DashPayProfile? {
            reads.append(identityId)
            let mine = answer
            whileReading?()
            if holdNext {
                holdNext = false
                await withCheckedContinuation { held = $0 }
            }
            return try mine.get()
        }
    }

    private struct Refused: Error {}

    private final class Manager {}

    private let manager = Manager()
    private let fetching = Fetching()
    private var clockMs: UInt64 = 1_000_000
    private var current: IdentityShieldedScope?
    private var rebuilds = 0

    private let owner = Data(repeating: 0x0A, count: 32)
    private let cached = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                             profileDisplayName: "Alice", alias: nil,
                                             createdAt: Date(timeIntervalSince1970: 1))
    private var contactId: Data { cached.contactIdentityId }

    override func setUp() {
        super.setUp()
        current = scope()
    }

    private func scope(wallet: UInt8 = 0x71, network: Network = .testnet, identity: Data? = nil)
        -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: wallet, count: 32),
                              network: IdentityShieldedScope.networkKey(network),
                              identityId: identity ?? owner, identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func makeRefresher() -> ContactProfileRefresher {
        ContactProfileRefresher(
            fetching: fetching,
            scope: { [unowned self] in current },
            now: { [unowned self] in Date(timeIntervalSince1970: Double(clockMs) / 1000) },
            changed: { [unowned self] in rebuilds += 1 })
    }

    private func profile(_ name: String?, avatar: String? = nil, message: String? = nil) -> DashPayProfile {
        DashPayProfile(displayName: name, publicMessage: message, avatarUrl: avatar)
    }

    // MARK: - A fresh read

    /// A read shows its name, avatar and message over the cached ones and has the list rebuilt; the rest of the
    /// contact, the shielded address History names payments by included, stays as cached.
    func testAFreshReadShowsOverTheCachedProfile() async {
        let refresher = makeRefresher()
        var withAddress = cached
        withAddress.shieldedAddress = Data(repeating: 0xD4, count: 43)
        fetching.answer = .success(profile("Alicia", avatar: "https://example.org/a.png", message: "hi"))

        await refresher.refresh(contactIdentityId: contactId)

        XCTAssertEqual(fetching.reads, [contactId])
        XCTAssertEqual(rebuilds, 1)
        let shown = refresher.shown(withAddress, ownerIdentityId: owner, cachedCheckedAtMs: clockMs - 1)
        XCTAssertEqual(shown.displayTitle, "Alicia")
        XCTAssertEqual(shown.avatarURL, "https://example.org/a.png")
        XCTAssertEqual(shown.publicMessage, "hi")
        XCTAssertEqual(shown.shieldedAddress, withAddress.shieldedAddress)
        XCTAssertEqual(shown.username, "alice")
        XCTAssertEqual(shown.relationship, .established)
        XCTAssertEqual(refresher.shown(withAddress, ownerIdentityId: owner, cachedCheckedAtMs: nil).displayTitle,
                       "Alicia", "a contact with no cached profile shows the read too")
    }

    /// A contact who removed their profile shows no name and no avatar, as the SDK's own refresh would.
    func testAReadOfNoProfileShowsNoNameAndNoAvatar() async {
        let refresher = makeRefresher()
        var withAvatar = cached
        withAvatar = withAvatar.withProfile(.init(displayName: "Alice", avatarURL: "https://example.org/a.png",
                                                  publicMessage: nil))
        fetching.answer = .success(nil)

        await refresher.refresh(contactIdentityId: contactId)

        let shown = refresher.shown(withAvatar, ownerIdentityId: owner, cachedCheckedAtMs: nil)
        XCTAssertNil(shown.profileDisplayName)
        XCTAssertNil(shown.avatarURL)
        XCTAssertEqual(shown.displayTitle, "alice")
    }

    /// Only the contact read changes: another contact shows as cached.
    func testAnotherContactShowsAsCached() async {
        let refresher = makeRefresher()
        fetching.answer = .success(profile("Alicia"))
        await refresher.refresh(contactIdentityId: contactId)
        let bob = ContactItem.fixture(idByte: 0xB0, relationship: .established, username: "bob",
                                      profileDisplayName: "Bob", createdAt: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(refresher.shown(bob, ownerIdentityId: owner, cachedCheckedAtMs: nil), bob)
    }

    // MARK: - Until the cache is as recent

    /// A cached profile the SDK checked at or after the read started is at least as recent: it replaces the read for
    /// good. One checked before it does not.
    func testACachedProfileCheckedAtOrAfterTheReadStartedReplacesIt() async {
        let refresher = makeRefresher()
        let started = clockMs
        fetching.answer = .success(profile("Alicia"))
        await refresher.refresh(contactIdentityId: contactId)

        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: started - 1).displayTitle,
                       "Alicia")
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: started), cached)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: started - 1), cached,
                       "the read is gone once a newer cache replaced it")
    }

    /// Two reads of one contact: the one started last is kept, whichever lands last.
    func testAnEarlierReadLandingLastDoesNotReplaceALaterOne() async {
        let refresher = makeRefresher()
        fetching.answer = .success(profile("Older"))
        fetching.holdNext = true
        let first = Task { await refresher.refresh(contactIdentityId: contactId) }
        for _ in 0 ..< 200 where !fetching.isHeld { await Task.yield() }
        XCTAssertTrue(fetching.isHeld)

        clockMs += 10
        fetching.answer = .success(profile("Newer"))
        await refresher.refresh(contactIdentityId: contactId)
        fetching.release()
        await first.value

        XCTAssertEqual(fetching.reads.count, 2)
        XCTAssertEqual(rebuilds, 1, "the earlier read landing last has nothing rebuilt")
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil).displayTitle, "Newer")
    }

    // MARK: - A failed read

    /// A failed read keeps the cached profile and has nothing rebuilt.
    func testAFailedReadKeepsTheCachedProfile() async {
        let refresher = makeRefresher()
        fetching.answer = .failure(Refused())

        await refresher.refresh(contactIdentityId: contactId)

        XCTAssertEqual(rebuilds, 0)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil), cached)
    }

    /// A failed read leaves an earlier kept read as it was.
    func testAFailedReadLeavesAnEarlierReadKept() async {
        let refresher = makeRefresher()
        fetching.answer = .success(profile("Alicia"))
        await refresher.refresh(contactIdentityId: contactId)
        clockMs += 10
        fetching.answer = .failure(Refused())
        await refresher.refresh(contactIdentityId: contactId)

        XCTAssertEqual(rebuilds, 1)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil).displayTitle, "Alicia")
    }

    // MARK: - Scope

    /// Without an active identity nothing is read.
    func testWithoutAnActiveIdentityNothingIsRead() async {
        let refresher = makeRefresher()
        current = nil
        await refresher.refresh(contactIdentityId: contactId)
        XCTAssertEqual(fetching.reads, [])
        XCTAssertEqual(rebuilds, 0)
    }

    /// A read that lands after another wallet, network or identity became active, or after a wipe, is dropped.
    func testAReadLandingAfterASwitchOrAWipeIsDropped() async {
        let changes: [(String, IdentityShieldedScope?)] = [
            ("wallet", scope(wallet: 0x72)),
            ("network", scope(network: .mainnet)),
            ("identity", scope(identity: Data(repeating: 0x0B, count: 32))),
            ("wipe", nil),
        ]
        for (name, changed) in changes {
            current = scope()
            rebuilds = 0
            let refresher = makeRefresher()
            fetching.answer = .success(profile("Alicia"))
            fetching.whileReading = { [unowned self] in current = changed }

            await refresher.refresh(contactIdentityId: contactId)

            XCTAssertEqual(rebuilds, 0, name)
            current = scope()
            XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil), cached, name)
        }
        fetching.whileReading = nil
    }

    /// A kept read shows only under the scope and the owner it was read for: after a switch or a wipe it is gone,
    /// also when the first scope comes back.
    func testAKeptReadShowsOnlyUnderItsScopeAndOwner() async {
        let refresher = makeRefresher()
        fetching.answer = .success(profile("Alicia"))
        await refresher.refresh(contactIdentityId: contactId)

        let otherOwner = Data(repeating: 0x0B, count: 32)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: otherOwner, cachedCheckedAtMs: nil), cached)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil), cached,
                       "a list built for another owner dropped the read")

        await refresher.refresh(contactIdentityId: contactId)
        current = scope(network: .mainnet)
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil), cached)
        current = scope()
        XCTAssertEqual(refresher.shown(cached, ownerIdentityId: owner, cachedCheckedAtMs: nil), cached,
                       "the read is gone, not hidden, once the scope changed")
    }
}
#endif
