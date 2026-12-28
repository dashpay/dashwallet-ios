@testable import dashpay
import SwiftDashSDK
import XCTest

@MainActor
final class ProfileShieldedAddressReaderTests: XCTestCase {
    // MARK: - Fixtures

    /// 43 raw bytes the SDK's own conversion reads as a shielded address: the diversifier is free, and the
    /// transmission key is searched for until the SDK accepts it, so the fixture is valid by the SDK's rule.
    static let validShieldedBytes: Data = {
        for first in UInt8(1)...UInt8(200) {
            var bytes = Data(repeating: 7, count: 11)
            bytes.append(first)
            bytes.append(Data(repeating: 0, count: 31))
            if DashPayProfile.paymentAddressString(kind: .shielded, bytes: bytes, network: .testnet) != nil {
                return bytes
            }
        }
        return Data()
    }()

    private func response(_ documents: [[String: Any]]) -> [String: Any] {
        ["documents": documents, "totalCount": documents.count]
    }

    private func profile(_ fields: [String: Any]) -> [String: Any] {
        var document: [String: Any] = [
            "$id": "6cSbshXPdGr2Pf4KWTYyYZiu1XUHTDQ5XrvvXmTmoiM9",
            "$ownerId": "4EfA9Jrvv3nnCFdSf7fad59851iiTRZ6Wcu6YVJ4iSeF",
            "$revision": 2,
            "$createdAt": 1_764_590_000_000,
            "$updatedAt": 1_764_590_100_000,
        ]
        fields.forEach { document[$0.key] = $0.value }
        return document
    }

    private func decode(
        _ response: [String: Any]
    ) -> Result<ProfileShieldedAddressDocument, ProfileShieldedAddressReadFailure> {
        ProfileShieldedAddressReader.decode(response: response, network: .testnet)
    }

    func testTheFixtureIsAValidShieldedAddressForTheSDK() {
        XCTAssertEqual(Self.validShieldedBytes.count, 43)
    }

    // MARK: - Edge cases (T2)

    func testAnAnswerWithoutADocumentsArrayIsAFailedReadNeverNotPublished() {
        XCTAssertEqual(decode([:]), .failure(.malformedAnswer))
        XCTAssertEqual(decode(["documents": "none"]), .failure(.malformedAnswer))
    }

    func testZeroDocumentsIsNoProfileWithNoAddressAndNoOtherField() {
        XCTAssertEqual(decode(response([])),
                       .success(ProfileShieldedAddressDocument(shieldedAddress: nil, profileExists: false,
                                                               hasOtherFields: false)))
    }

    func testAValidShieldedAddressIsReadAsItsBytes() {
        let document = profile(["displayName": "Alice",
                                "shieldedAddress": Self.validShieldedBytes.base64EncodedString()])
        XCTAssertEqual(decode(response([document])),
                       .success(ProfileShieldedAddressDocument(shieldedAddress: Self.validShieldedBytes,
                                                               profileExists: true, hasOtherFields: true)))
    }

    func testAShieldedAddressAsAnArrayOfNumbersIsReadToo() {
        let numbers = Self.validShieldedBytes.map { NSNumber(value: $0) }
        let document = profile(["publicMessage": "hi", "shieldedAddress": numbers])
        XCTAssertEqual(try decode(response([document])).get().shieldedAddress, Self.validShieldedBytes)
    }

    func testBytesThatAreNotAValidShieldedAddressReadAsNoneThatHoldsAnUnreadableAddress() {
        let short = profile(["displayName": "Alice",
                             "shieldedAddress": Data(repeating: 7, count: 42).base64EncodedString()])
        var badKey = Data(repeating: 7, count: 11)
        badKey.append(Data(repeating: 0, count: 32))
        let identityKey = profile(["displayName": "Alice", "shieldedAddress": badKey.base64EncodedString()])
        XCTAssertNil(DashPayProfile.paymentAddressString(kind: .shielded, bytes: badKey, network: .testnet))
        for document in [short, identityKey] {
            XCTAssertEqual(decode(response([document])),
                           .success(ProfileShieldedAddressDocument(shieldedAddress: nil, profileExists: true,
                                                                   hasOtherFields: true,
                                                                   holdsUnreadableAddress: true)))
        }
        let absent = profile(["displayName": "Alice"])
        XCTAssertFalse(try decode(response([absent])).get().holdsUnreadableAddress)
        for emptyValue: Any in ["", [NSNumber]()] {
            let empty = profile(["displayName": "Alice", "shieldedAddress": emptyValue])
            XCTAssertEqual(decode(response([empty])),
                           .success(ProfileShieldedAddressDocument(shieldedAddress: nil, profileExists: true,
                                                                   hasOtherFields: true)),
                           "an empty value is no value, not an unreadable address")
        }
    }

    func testANumberThatIsNotExactlyAByteIsAFailedReadNeverTruncated() {
        let bad: [NSNumber] = [NSNumber(value: 1.5), NSNumber(value: 256), NSNumber(value: -1),
                               NSNumber(value: 255.0001), NSNumber(value: Double.nan), NSNumber(value: Double.infinity),
                               NSNumber(value: true), NSNumber(value: Int64.max), NSNumber(value: UInt64.max)]
        for number in bad {
            var numbers = Self.validShieldedBytes.map { NSNumber(value: $0) }
            numbers[numbers.count - 1] = number
            let document = profile(["displayName": "Alice", "shieldedAddress": numbers])
            XCTAssertEqual(decode(response([document])), .failure(.malformedAnswer), "\(number)")
        }
        XCTAssertEqual(ProfileShieldedAddressReader.byte(of: NSNumber(value: 7.0)), 7)
        XCTAssertEqual(ProfileShieldedAddressReader.byte(of: NSNumber(value: UInt8(255))), 255)
    }

    func testAShieldedFieldOfAnUnexpectedShapeIsAFailedReadNeverNone() {
        let document = profile(["displayName": "Alice", "shieldedAddress": 42])
        XCTAssertEqual(decode(response([document])), .failure(.malformedAnswer))
    }

    func testOnlyTheShieldedFieldSetHasNoOtherFields() {
        let document = profile(["shieldedAddress": Self.validShieldedBytes.base64EncodedString()])
        XCTAssertFalse(try decode(response([document])).get().hasOtherFields)
        XCTAssertTrue(try decode(response([document])).get().profileExists)
    }

    func testAnEmptyDisplayNameAndAnAvatarCountAsOtherFields() {
        let document = profile(["displayName": "", "avatarUrl": "https://example.org/a.png",
                                "shieldedAddress": Self.validShieldedBytes.base64EncodedString()])
        XCTAssertTrue(try decode(response([document])).get().hasOtherFields)
    }

    func testEachOtherProfileFieldCountsAndANullDoesNot() {
        let fields = ["displayName", "publicMessage", "avatarUrl", "avatarHash", "avatarFingerprint",
                      "corePaymentAddress", "platformPaymentAddress", "postQuantumPlatformPaymentAddress"]
        // Every non-shielded property of DashPay v1–v4's profile; a new one must be added here and to the reader.
        XCTAssertEqual(Set(ProfileShieldedAddressReader.otherFieldNames), Set(fields))
        for field in fields {
            let document = profile([field: "AQID"])
            XCTAssertTrue(try decode(response([document])).get().hasOtherFields, field)
        }
        let nulls = profile(["displayName": NSNull(),
                             "shieldedAddress": Self.validShieldedBytes.base64EncodedString()])
        XCTAssertFalse(try decode(response([nulls])).get().hasOtherFields)
    }

    func testTheProfileQueryAsksForASecondDocumentSoMoreThanOneCanBeSeen() async throws {
        struct Query: Equatable {
            let contractId: String
            let documentType: String
            let whereClause: String
            let limit: UInt32
        }
        var queries: [Query] = []
        let calls = SwiftDashSDKProfileShieldedAddressCalls(
            manager: { nil }, wallet: { nil }, sdk: { nil }, network: { .testnet },
            query: { contractId, documentType, whereClause, limit in
                queries.append(Query(contractId: contractId, documentType: documentType, whereClause: whereClause,
                                     limit: limit))
                return ["documents": []]
            })
        _ = try await calls.profileDocuments(scope: scope)
        XCTAssertEqual(queries, [Query(
            contractId: DWDashPayIdentityKeys.dashPayContractId.toBase58String(), documentType: "profile",
            whereClause: "[[\"$ownerId\",\"==\",\"\(scope.identityId.toBase58String())\"]]", limit: 2)])
    }

    func testMoreThanOneProfileDocumentIsAFailedRead() {
        XCTAssertEqual(decode(response([profile(["displayName": "A"]), profile(["displayName": "B"])])),
                       .failure(.malformedAnswer))
    }

    // MARK: - Reading the state (T3)

    private struct FakeFailure: Error {}

    /// The SDK seam: answers as set, records each call, and can hold the profile query until released.
    @MainActor
    final class FakeCalls: ProfileShieldedAddressCalls {
        var defaultAddress: Result<Data?, Error> = .success(Data(repeating: 1, count: 43))
        var support: Result<Bool, Error> = .success(true)
        var documents: Result<[String: Any], Error> = .success(["documents": []])
        var ownership: Result<Bool?, Error> = .success(true)
        var holdQuery = false
        /// Runs inside the synchronous default-address call, as a slow SDK call on the main actor would.
        var onDefaultAddress: (() -> Void)?
        private var heldQuery: CheckedContinuation<Void, Never>?
        private(set) var calls: [String] = []

        func defaultAddress(scope: IdentityShieldedScope) throws -> Data? {
            calls.append("defaultAddress")
            onDefaultAddress?()
            return try defaultAddress.get()
        }

        func supportsShieldedAddress(scope: IdentityShieldedScope) async throws -> Bool {
            calls.append("support")
            return try support.get()
        }

        func profileDocuments(scope: IdentityShieldedScope) async throws -> [String: Any] {
            calls.append("query")
            if holdQuery { await withCheckedContinuation { heldQuery = $0 } }
            return try documents.get()
        }

        func isOwn(_ address: Data, scope: IdentityShieldedScope) throws -> Bool? {
            calls.append("ownership")
            return try ownership.get()
        }

        func releaseQuery() {
            heldQuery?.resume()
            heldQuery = nil
        }

        var queryIsHeld: Bool { heldQuery != nil }
    }

    /// A clock whose limit passes only when the test says so.
    @MainActor
    final class FakeClock: ProfileShieldedAddressClock {
        var now = Date(timeIntervalSince1970: 1_764_590_000)
        private(set) var sleeps: [TimeInterval] = []
        private var sleepers: [UUID: CheckedContinuation<Void, Never>] = [:]

        /// Ends when the test passes time, or at once when its task is cancelled.
        func sleep(seconds: TimeInterval) async {
            sleeps.append(seconds)
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled { continuation.resume() } else { sleepers[id] = continuation }
                }
            } onCancel: {
                Task { @MainActor in self.wake(id) }
            }
        }

        func pass(_ seconds: TimeInterval) {
            now += seconds
            let waiting = sleepers
            sleepers = [:]
            waiting.values.forEach { $0.resume() }
        }

        var sleeping: Int { sleepers.count }

        private func wake(_ id: UUID) {
            sleepers.removeValue(forKey: id)?.resume()
        }
    }

    private let scope = IdentityShieldedScope(walletId: Data(repeating: 3, count: 32), network: "1",
                                              identityId: Data(repeating: 5, count: 32), identityIndex: 1,
                                              managerInstance: ObjectIdentifier(NSObject.self))

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private let recordSuite = "ProfileShieldedAddressReaderTests.\(UUID().uuidString)"
    private lazy var recordDefaults = UserDefaults(suiteName: recordSuite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: recordDefaults)

    override func tearDown() {
        recordDefaults.removePersistentDomain(forName: recordSuite)
        super.tearDown()
    }

    private func reader(_ calls: FakeCalls, _ clock: FakeClock? = nil) -> ProfileShieldedAddressReader {
        ProfileShieldedAddressReader(calls: calls, record: record, clock: clock ?? FakeClock())
    }

    private func named(_ bytes: Data, otherFields: Bool = true) -> [String: Any] {
        var document = profile(["shieldedAddress": bytes.base64EncodedString()])
        if otherFields { document["displayName"] = "Alice" }
        return response([document])
    }

    func testADefaultAddressTheWalletCannotNameIsNotReadyBeforeAnyNetworkCall() async {
        let calls = FakeCalls()
        calls.defaultAddress = .success(nil)
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .notReady)
        XCTAssertEqual(calls.calls, ["defaultAddress"])
    }

    func testAFailedDefaultAddressCallIsNotKnown() async {
        let calls = FakeCalls()
        calls.defaultAddress = .failure(SwiftDashSDKIdentityShieldedCalls.CallError.managerChanged)
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .notKnown)
    }

    func testASupportCheckAnsweringNoIsUnsupported() async {
        let calls = FakeCalls()
        calls.support = .success(false)
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .unsupported)
        XCTAssertFalse(calls.calls.contains("query"))
    }

    func testAFailedSupportCheckIsNotKnownNeverUnsupported() async {
        let calls = FakeCalls()
        calls.support = .failure(FakeFailure())
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .notKnown)
    }

    func testAFailedReadIsNotShownAsNotPublished() async {
        let calls = FakeCalls()
        calls.documents = .failure(FakeFailure())
        let failed = await reader(calls).read(scope: scope)
        XCTAssertEqual(failed, .notKnown)
        calls.documents = .success(["unexpected": true])
        let malformed = await reader(calls).read(scope: scope)
        XCTAssertEqual(malformed, .notKnown)
    }

    func testNoProfileIsNotPublishedWithNoProfileAndNoOtherField() async {
        let result = await reader(FakeCalls()).read(scope: scope)
        XCTAssertEqual(result, .reading(ShieldedAddressReading(address: .none, profileExists: false,
                                                               hasOtherFields: false)))
    }

    func testTheIdentitysDefaultAddressIsOwn() async {
        let calls = FakeCalls()
        calls.defaultAddress = .success(Self.validShieldedBytes)
        calls.documents = .success(named(Self.validShieldedBytes))
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .reading(ShieldedAddressReading(address: .own, profileExists: true,
                                                               hasOtherFields: true)))
        XCTAssertEqual(calls.calls, ["defaultAddress", "support", "query", "ownership"])
    }

    func testAnotherAddressOfTheIdentitysOwnAccountIsAnotherAddressSoReplaceIsOffered() async {
        // A fresh (diversified) address of the same account, possibly handed to a contact (AC-02, OD-22).
        let calls = FakeCalls()
        calls.defaultAddress = .success(Data(repeating: 1, count: 43))
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.ownership = .success(true)
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .reading(ShieldedAddressReading(address: .other(Self.validShieldedBytes),
                                                               profileExists: true, hasOtherFields: true,
                                                               isOwnAccountAddress: true)))
    }

    func testAnAddressTheWalletDoesNotOwnIsAnotherAddressWithItsBytes() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes, otherFields: false))
        calls.ownership = .success(false)
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .reading(ShieldedAddressReading(address: .other(Self.validShieldedBytes),
                                                               profileExists: true, hasOtherFields: false)))
    }

    func testAnOwnershipCheckWithoutAnAnswerIsNotKnownNeverAnotherAddress() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.ownership = .success(nil)
        let unbound = await reader(calls).read(scope: scope)
        XCTAssertEqual(unbound, .notKnown)
        calls.ownership = .failure(SwiftDashSDKIdentityShieldedCalls.CallError.managerChanged)
        let refused = await reader(calls).read(scope: scope)
        XCTAssertEqual(refused, .notKnown)
    }

    func testAnInvalidAddressOnTheProfileReadsAsNotPublishedHoldingAnUnreadableAddressWithoutAnOwnershipCheck() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Data(repeating: 7, count: 42)))
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result, .reading(ShieldedAddressReading(address: .none, profileExists: true,
                                                               hasOtherFields: true, holdsUnreadableAddress: true)))
        XCTAssertFalse(calls.calls.contains("ownership"))
    }

    func testAReadThatTakesLongerThanThirtySecondsIsNotKnownAndItsLateAnswerIsDropped() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        calls.documents = .success(named(Self.validShieldedBytes))
        let clock = FakeClock()
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        XCTAssertTrue(calls.queryIsHeld)
        XCTAssertEqual(clock.sleeps, [30])

        clock.pass(31)
        let result = await read.value
        XCTAssertEqual(result, .notKnown)

        calls.releaseQuery()
        await settle()
        XCTAssertFalse(calls.calls.contains("ownership"), "the late answer went on to the ownership check")
    }

    func testAnAnswerCompletingAfterTheDeadlineIsNotKnownEvenBeforeTheTimerFires() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        calls.documents = .success(named(Self.validShieldedBytes))
        let clock = FakeClock()
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        // The limit passed while the timer had no chance to run: its sleep is still pending.
        clock.now += 31
        calls.releaseQuery()
        let result = await read.value
        XCTAssertEqual(result, .notKnown)
    }

    func testTheDeadlineCountsFromTheReadsStartNotFromTheTimersStart() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        let clock = FakeClock()
        // The synchronous default-address call takes 20 s before the timer task gets to run.
        calls.onDefaultAddress = { clock.now += 20 }
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        XCTAssertEqual(clock.sleeps, [10])
        clock.pass(10)
        let result = await read.value
        XCTAssertEqual(result, .notKnown)
        calls.releaseQuery()
    }

    func testACancelledCallerResumesAtOnceAsNotKnownAndTheLateAnswerIsDropped() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        calls.documents = .success(named(Self.validShieldedBytes))
        let clock = FakeClock()
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        XCTAssertTrue(calls.queryIsHeld)
        read.cancel()
        let result = await read.value
        XCTAssertEqual(result, .notKnown)
        calls.releaseQuery()
        await settle()
        XCTAssertFalse(calls.calls.contains("ownership"), "the cancelled read went on to the ownership check")
        XCTAssertEqual(clock.sleeping, 0, "the timer still sleeps after the read ended")
    }

    func testAReadEndsItsTimer() async {
        let clock = FakeClock()
        _ = await reader(FakeCalls(), clock).read(scope: scope)
        await settle()
        XCTAssertEqual(clock.sleeping, 0)
    }

    func testAReadAnsweredInTimeIsNotCutByTheLimit() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        let clock = FakeClock()
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        calls.releaseQuery()
        let result = await read.value
        XCTAssertEqual(result.reading?.address, ShieldedAddressReading.Address.none)
        clock.pass(31)
    }

    func testReadingNeverWrites() async {
        // The seam has no write call at all; every read path calls only the four read calls.
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        for ownership in [true, false] {
            calls.ownership = .success(ownership)
            _ = await reader(calls).read(scope: scope)
        }
        XCTAssertEqual(Set(calls.calls), ["defaultAddress", "support", "query", "ownership"])
    }

    func testTheDefaultAddressIsReadFromTheSeam() {
        let calls = FakeCalls()
        XCTAssertEqual(reader(calls).defaultAddress(scope: scope), Data(repeating: 1, count: 43))
        calls.defaultAddress = .success(nil)
        XCTAssertNil(reader(calls).defaultAddress(scope: scope))
        calls.defaultAddress = .failure(FakeFailure())
        XCTAssertNil(reader(calls).defaultAddress(scope: scope))
    }

    // MARK: - The publish record

    func testTheOwnAddressRecordsTheMarkAndPublished() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.defaultAddress = .success(Self.validShieldedBytes)
        calls.ownership = .success(true)
        _ = await reader(calls).read(scope: scope)
        XCTAssertTrue(record.isMarked(scope))
        XCTAssertEqual(record.lastKnownState(scope), .published)
    }

    func testAReadingAWriteOfThisDeviceCrossedRecordsTheMarkButNoState() async {
        record.setLastKnownState(.published, scope: scope)
        record.setCreditsMessage(scope, since: record.ticket(scope))
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.ownership = .success(false)
        calls.holdQuery = true
        let sut = reader(calls)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        // The write ends while the reading is in flight; the reader tells the record.
        sut.profileWriteEnded(scope: scope)
        calls.releaseQuery()
        _ = await read.value
        XCTAssertEqual(record.lastKnownState(scope), .published, "a reading from before the write replaced the state")
        XCTAssertTrue(record.isMarked(scope), "another address is true of any proved reading")
        XCTAssertFalse(record.hasCreditsMessage(scope))
    }

    func testAReadThatShowsTheOwnAddressEndsTheCreditsMessage() async {
        record.setCreditsMessage(scope, since: record.ticket(scope))
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.defaultAddress = .success(Self.validShieldedBytes)
        calls.ownership = .success(true)
        _ = await reader(calls).read(scope: scope)
        XCTAssertFalse(record.hasCreditsMessage(scope), "the address is published: the message no longer applies")
    }

    func testAReadThatShowsAnotherAddressEndsTheCreditsMessage() async {
        record.setCreditsMessage(scope, since: record.ticket(scope))
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.ownership = .success(false)
        _ = await reader(calls).read(scope: scope)
        XCTAssertFalse(record.hasCreditsMessage(scope), "another address ends the publish: the message no longer applies")
    }

    func testAReadThatShowsAValueThatIsNotAnAddressEndsTheCreditsMessage() async {
        record.setCreditsMessage(scope, since: record.ticket(scope))
        let calls = FakeCalls()
        calls.documents = .success(named(Data(repeating: 7, count: 42)))
        _ = await reader(calls).read(scope: scope)
        XCTAssertFalse(record.hasCreditsMessage(scope))
    }

    func testAReadThatShowsNoAddressKeepsTheCreditsMessage() async {
        record.setCreditsMessage(scope, since: record.ticket(scope))
        _ = await reader(FakeCalls()).read(scope: scope)
        XCTAssertTrue(record.hasCreditsMessage(scope))
    }

    func testAnotherAddressRecordsTheMarkAndNotPublished() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        calls.ownership = .success(false)
        _ = await reader(calls).read(scope: scope)
        XCTAssertTrue(record.isMarked(scope))
        XCTAssertEqual(record.lastKnownState(scope), .notPublished)
    }

    func testAFieldThatIsNotAnAddressOfTheNetworkRecordsTheMarkAndNotPublished() async {
        let calls = FakeCalls()
        calls.documents = .success(response([profile(["displayName": "Alice",
                                                      "shieldedAddress": Data(repeating: 7, count: 42)
                                                          .base64EncodedString()])]))
        let result = await reader(calls).read(scope: scope)
        XCTAssertEqual(result.reading?.address, ShieldedAddressReading.Address.none)
        XCTAssertEqual(result.reading?.holdsUnreadableAddress, true)
        XCTAssertTrue(record.isMarked(scope))
        XCTAssertEqual(record.lastKnownState(scope), .notPublished)
    }

    func testNoAddressRecordsNotPublishedWithoutTheMark() async {
        for documents in [response([]), response([profile(["displayName": "Alice"])])] {
            let calls = FakeCalls()
            calls.documents = .success(documents)
            _ = await reader(calls).read(scope: scope)
            XCTAssertFalse(record.isMarked(scope))
            XCTAssertEqual(record.lastKnownState(scope), .notPublished)
        }
    }

    func testNoAddressAfterARemoveKeepsTheMark() async {
        let calls = FakeCalls()
        calls.documents = .success(named(Self.validShieldedBytes))
        _ = await reader(calls).read(scope: scope)
        calls.documents = .success(response([profile(["displayName": "Alice"])]))
        _ = await reader(calls).read(scope: scope)
        XCTAssertTrue(record.isMarked(scope))
        XCTAssertEqual(record.lastKnownState(scope), .notPublished)
    }

    func testReadingsThatProveNothingRecordNothingAndKeepThePreviousState() async {
        let published = FakeCalls()
        published.documents = .success(response([]))
        _ = await reader(published).read(scope: scope)
        XCTAssertEqual(record.lastKnownState(scope), .notPublished)

        let notReady = FakeCalls()
        notReady.defaultAddress = .success(nil)
        let unsupported = FakeCalls()
        unsupported.support = .success(false)
        let failedQuery = FakeCalls()
        failedQuery.documents = .failure(FakeFailure())
        let unknownOwnership = FakeCalls()
        unknownOwnership.documents = .success(named(Self.validShieldedBytes))
        unknownOwnership.ownership = .success(nil)
        for calls in [notReady, unsupported, failedQuery, unknownOwnership] {
            _ = await reader(calls).read(scope: scope)
            XCTAssertFalse(record.isMarked(scope))
            XCTAssertEqual(record.lastKnownState(scope), .notPublished)
        }
    }

    func testAReadThatEndsAfterAWipeRecordsNothing() async {
        let wallet = scope.walletId.hexEncodedString()
        for clear in [{ (r: ProfileShieldedAddressPublishRecord) in r.clearAll() },
                      { (r: ProfileShieldedAddressPublishRecord) in r.clear(walletIdHex: wallet) }] {
            let calls = FakeCalls()
            calls.holdQuery = true
            calls.documents = .success(named(Self.validShieldedBytes))
            let sut = reader(calls)
            let read = Task { await sut.read(scope: self.scope) }
            await settle()
            XCTAssertTrue(calls.queryIsHeld)
            clear(ProfileShieldedAddressPublishRecord(defaults: recordDefaults))
            calls.releaseQuery()
            _ = await read.value
            XCTAssertFalse(record.isMarked(scope), "the read started before the wipe: its reading is not recorded")
            XCTAssertNil(record.lastKnownState(scope))
        }
    }

    func testAReadThatEndsAfterAWipeKeepsTheCreditsMessageTheNewWalletSet() async {
        let wallet = scope.walletId.hexEncodedString()
        let own = FakeCalls()
        own.documents = .success(named(Self.validShieldedBytes))
        own.defaultAddress = .success(Self.validShieldedBytes)
        own.ownership = .success(true)
        let other = FakeCalls()
        other.documents = .success(named(Self.validShieldedBytes))
        other.ownership = .success(false)
        let unreadable = FakeCalls()
        unreadable.documents = .success(named(Data(repeating: 7, count: 42)))
        for (name, calls) in [("own", own), ("another", other), ("not an address", unreadable)] {
            for clear in [{ (r: ProfileShieldedAddressPublishRecord) in r.clearAll() },
                          { (r: ProfileShieldedAddressPublishRecord) in r.clear(walletIdHex: wallet) }] {
                calls.holdQuery = true
                let sut = reader(calls)
                let read = Task { await sut.read(scope: self.scope) }
                await settle()
                XCTAssertTrue(calls.queryIsHeld)
                clear(ProfileShieldedAddressPublishRecord(defaults: recordDefaults))
                // The same seed re-imported: its automatic write is refused for credits while the old read runs.
                record.setCreditsMessage(scope, since: record.ticket(scope))
                calls.releaseQuery()
                _ = await read.value
                XCTAssertTrue(record.hasCreditsMessage(scope),
                              "\(name): the read started before the wipe, so it does not end the new wallet's message")
                record.clearCreditsMessage(scope)
            }
        }
    }

    func testAReadCutByTheLimitRecordsNothingEvenWhenItsAnswerArrivesLate() async {
        let calls = FakeCalls()
        calls.holdQuery = true
        calls.documents = .success(named(Self.validShieldedBytes))
        let clock = FakeClock()
        let sut = reader(calls, clock)
        let read = Task { await sut.read(scope: self.scope) }
        await settle()
        clock.pass(31)
        let result = await read.value
        XCTAssertEqual(result, .notKnown)
        calls.releaseQuery()
        await settle()
        XCTAssertFalse(record.isMarked(scope))
        XCTAssertNil(record.lastKnownState(scope))
    }

    func testAMainnetReadingIsRecordedTheSameWay() async {
        let mainnet = IdentityShieldedScope(walletId: scope.walletId,
                                            network: IdentityShieldedScope.networkKey(.mainnet),
                                            identityId: scope.identityId, identityIndex: 1,
                                            managerInstance: scope.managerInstance)
        let calls = FakeCalls()
        calls.documents = .success(response([]))
        _ = await reader(calls).read(scope: mainnet)
        XCTAssertEqual(record.lastKnownState(mainnet), .notPublished)
        XCTAssertNil(record.lastKnownState(scope))
    }
}
