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

@MainActor
private final class StubReview: ContactTipReviewing {
    var result: Result<ShieldedTipReview, Error> = .failure(PlatformWalletError.unknown("not set"))
    var calls: [(username: String, contactIdentityId: Data, source: ShieldedTipSource)] = []
    var hold = false
    private var held: CheckedContinuation<Void, Never>?

    var isHeld: Bool { held != nil }

    func release() {
        held?.resume()
        held = nil
    }

    func reviewShieldedTip(
        source: ShieldedTipSource, username: String, contactIdentityId: Data
    ) async throws -> ShieldedTipReview {
        calls.append((username, contactIdentityId, source))
        if hold { await withCheckedContinuation { held = $0 } }
        return try result.get()
    }
}

@MainActor
private final class StubReadiness: ShieldedAccountsReadiness {
    var isReady = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isWaitedFor: Bool { !waiters.isEmpty }

    func becomeReady() {
        isReady = true
        waiters.forEach { $0.resume() }
        waiters = []
    }

    func waitUntilReady() async {
        guard !isReady else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private final class StubNames: RecipientNameReading {
    var result: Result<String?, Error> = .success("Alice Smith")
    var calls: [Data] = []
    var hold = false
    private var held: CheckedContinuation<Void, Never>?

    func release() {
        held?.resume()
        held = nil
    }

    func displayName(identityId: Data) async throws -> String? {
        calls.append(identityId)
        if hold { await withCheckedContinuation { held = $0 } }
        return try result.get()
    }
}

/// The deadline: `sleep` waits until the test fires it.
@MainActor
private final class ManualDeadline {
    private var pending: CheckedContinuation<Void, Never>?
    var isArmed: Bool { pending != nil }

    func sleep(_ seconds: TimeInterval) async {
        XCTAssertEqual(seconds, 30)
        await withCheckedContinuation { pending = $0 }
    }

    func fire() {
        pending?.resume()
        pending = nil
    }
}

/// ADR-0003 of pay-contact-shielded: the contact's recipient is read through the tip review once per read, within
/// an app-side deadline of 30 seconds that also covers the wait for the shielded accounts.
@MainActor
final class ContactRecipientReaderTests: XCTestCase {
    private let contactId = Data(repeating: 0xC1, count: 32)
    private let review = ShieldedTipReview(
        recipient: ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                        address: Data(repeating: 0xD4, count: 43)),
        change: .new, unresolved: false)

    private struct Fixture {
        let sdk: StubReview
        let names: StubNames
        let readiness: StubReadiness
        let deadline: ManualDeadline
        let reader: ContactRecipientReader
    }

    private func makeFixture() -> Fixture {
        let sdk = StubReview()
        let readiness = StubReadiness()
        let deadline = ManualDeadline()
        let names = StubNames()
        let reader = ContactRecipientReader(reviewing: sdk, readiness: readiness, names: names,
                                            sleep: { await deadline.sleep($0) })
        return Fixture(sdk: sdk, names: names, readiness: readiness, deadline: deadline, reader: reader)
    }

    private func spin(until condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { await Task.yield() }
    }

    private func answer(for error: Error) async -> ContactRecipientAnswer {
        let f = makeFixture()
        f.sdk.result = .failure(error)
        return await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0))
    }

    // MARK: - Each answer

    func testAReviewIsPayableAndReadOnce() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        let answer = await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0))
        XCTAssertEqual(answer, .payable(review))
        XCTAssertEqual(f.sdk.calls.count, 1)
        XCTAssertEqual(f.sdk.calls.first?.username, "alice")
        XCTAssertEqual(f.sdk.calls.first?.contactIdentityId, contactId)
    }

    /// The review reads what is on file for the account the send pays from, so it is given that account.
    func testTheReviewIsGivenTheReadsSource() async {
        let identity = ShieldedTipSource.identity(Data(repeating: 0xA1, count: 32))
        for source in [ShieldedTipSource.account(0), identity] {
            let f = makeFixture()
            f.sdk.result = .success(review)
            _ = await f.reader.read(username: "alice", contactIdentityId: contactId, source: source)
            XCTAssertEqual(f.sdk.calls.map(\.source), [source])
        }
    }

    func testTheTypedRefusalsHaveTheirOwnAnswers() async {
        let usernameMoved = await answer(for: PlatformWalletError.shieldedTipRecipientMismatch("x"))
        XCTAssertEqual(usernameMoved, .usernameMoved)
        let notPublished = await answer(for: PlatformWalletError.shieldedTipNoShieldedAddress("x"))
        XCTAssertEqual(notPublished, .notPublished)
        let nameGone = await answer(for: PlatformWalletError.shieldedTipNameNotFound("x"))
        XCTAssertEqual(nameGone, .nameGone)
        // The review does not answer a changed recipient; if it did, it is a read that could not be checked.
        let changed = await answer(for: PlatformWalletError.shieldedTipRecipientChanged("x"))
        XCTAssertEqual(changed, .couldNotBeChecked)
    }

    /// A failed read is never shown as «has not published».
    func testEveryOtherErrorCouldNotBeChecked() async {
        struct Opaque: Error {}
        for error: Error in [PlatformWalletError.unknown("x"), PlatformWalletError.walletOperation("x"),
                             PlatformWalletError.identityLookupFailed("x"), Opaque()] {
            let result = await answer(for: error)
            XCTAssertEqual(result, .couldNotBeChecked, "\(error)")
        }
    }

    // MARK: - The deadline

    func testAnAnswerAfterTheDeadlineIsDropped() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        f.sdk.hold = true
        let read = Task { await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0)) }
        await spin { f.sdk.isHeld && f.deadline.isArmed }
        f.deadline.fire()
        let answer = await read.value
        XCTAssertEqual(answer, .couldNotBeChecked)
        f.sdk.release()
        XCTAssertEqual(f.sdk.calls.count, 1)
    }

    func testAccountsThatBecomeReadyWithinTheDeadlineAreReadOnce() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        f.readiness.isReady = false
        let read = Task { await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0)) }
        await spin { f.readiness.isWaitedFor }
        XCTAssertTrue(f.sdk.calls.isEmpty, "no review before the accounts are ready")
        f.readiness.becomeReady()
        let answer = await read.value
        XCTAssertEqual(answer, .payable(review))
        XCTAssertEqual(f.sdk.calls.count, 1)
    }

    func testAccountsNotReadyForTheWholeDeadlineCouldNotBeCheckedAndAreNeverReviewed() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        f.readiness.isReady = false
        let read = Task { await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0)) }
        await spin { f.readiness.isWaitedFor && f.deadline.isArmed }
        f.deadline.fire()
        let answer = await read.value
        XCTAssertEqual(answer, .couldNotBeChecked)
        f.readiness.becomeReady()
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertTrue(f.sdk.calls.isEmpty, "a read ended by its deadline makes no review afterwards")
    }

    // MARK: - Logs

    // MARK: - The recipient's name (pay-any-username AC-03)

    private func named(_ f: Fixture) -> Task<ContactRecipientAnswer, Never> {
        Task {
            await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0), withName: true)
        }
    }

    func testTheNameIsReadFromTheRecipientsProfile() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        let answer = await named(f).value
        XCTAssertEqual(answer, .payable(review, displayName: "Alice Smith"))
        XCTAssertEqual(f.names.calls, [contactId])
        XCTAssertEqual(f.sdk.calls.count, 1)
    }

    func testAContactsProfileIsNotRead() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        _ = await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0))
        XCTAssertTrue(f.names.calls.isEmpty)
    }

    func testAFailedProfileReadLeavesTheRecipientPayable() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        f.names.result = .failure(PlatformWalletError.unknown("offline"))
        let answer = await named(f).value
        XCTAssertEqual(answer, .payable(review))
        XCTAssertEqual(f.names.calls.count, 1)
    }

    func testAProfileNotReadByTheDeadlineLeavesTheRecipientPayable() async {
        let f = makeFixture()
        f.sdk.result = .success(review)
        f.names.hold = true
        let read = named(f)
        await spin { f.deadline.isArmed && !f.sdk.calls.isEmpty && !f.names.calls.isEmpty }
        for _ in 0 ..< 200 { await Task.yield() }
        f.deadline.fire()
        let answer = await read.value
        f.names.release()
        XCTAssertEqual(answer, .payable(review))
        XCTAssertEqual(f.names.calls.count, 1)
    }

    func testARefusalDoesNotWaitForTheProfile() async {
        let f = makeFixture()
        f.sdk.result = .failure(PlatformWalletError.shieldedTipNoShieldedAddress("none"))
        f.names.hold = true
        let answer = await named(f).value
        f.names.release()
        XCTAssertEqual(answer, .notPublished)
    }

    func testTheNameIsTheProfileDocumentsDisplayName() {
        func name(_ documents: [[String: Any]]) -> String? {
            LiveRecipientNameReading.displayName(in: ["documents": documents])
        }
        XCTAssertEqual(name([["displayName": "Alice Smith"]]), "Alice Smith")
        XCTAssertNil(name([["displayName": "  "]]))
        XCTAssertNil(name([["publicMessage": "hi"]]))
        XCTAssertNil(name([]))
        XCTAssertNil(LiveRecipientNameReading.displayName(in: [:]))
    }

    func testTheLogLinesNameNoUsernameOrIdentity() async {
        let capture = CapturingLogger(marker: "Contact recipient read")
        DDLog.add(capture, with: .all)
        let f = makeFixture()
        f.sdk.result = .success(review)
        _ = await f.reader.read(username: "alice", contactIdentityId: contactId, source: .account(0))
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts.count, 2, "\(capture.texts)")
        XCTAssertTrue(capture.texts.contains { $0.contains("payable") }, "\(capture.texts)")
        let hex = contactId.map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(capture.texts.contains { $0.contains("alice") || $0.contains(hex) }, "\(capture.texts)")
    }
}
