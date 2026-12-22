import SwiftDashSDK
import XCTest
@testable import dashpay

/// Stands in for the wallet and the SDK, and records what is asked of them.
@MainActor
final class FakeAppSignPlatform: AppSignPlatform {
    static let active = Data(repeating: 0x0A, count: 32)
    static let other = Data(repeating: 0x0B, count: 32)

    var network = DashConnectNetwork.testnet
    var walletIdHex = "aa"
    var identityId: Data? = FakeAppSignPlatform.active
    var contextError: Error?
    var endpoint: String?
    /// Runs inside `sign`, before it answers.
    var whileSigning: () -> Void = {}
    /// The identity the transition is for.
    var owner = FakeAppSignPlatform.active
    var key = AppTransitionSigningKey(id: 3, purpose: .transfer, securityLevel: .critical, keyType: .ecdsaSecp256k1)
    var summary = FakeAppSignPlatform.creditTransfer()
    var reviewError: Error?
    var signError: Error?
    var submitError: Error?
    var outcomes: [AppTransitionOutcome] = []
    var authorization: () async throws -> Void = {}
    /// Runs inside `submit`, before it answers.
    var whileSubmitting: () async -> Void = {}
    var identityKeys: [UInt32: AppSignIdentityKey] = [:]

    private(set) var calls: [String] = []
    private(set) var refreshed: [Data] = []
    private(set) var submitted: [(bytes: Data, mayHaveBeenSent: Bool)] = []

    /// Whether a wallet is known before the SDK runs.
    var knowsItsWallet = true

    func scope(on network: DashConnectNetwork) -> AppSignScope? {
        guard knowsItsWallet else { return nil }
        return AppSignScope(
            storeKey: "\(UserDefaultsDashConnectStore.keyPrefix)\(network.rawValue).\(walletIdHex)", endpoint: endpoint)
    }

    func context() async throws -> AppSignContext {
        if let contextError { throw contextError }
        knowsItsWallet = true
        return AppSignContext(scope: scope(on: network)!, walletIdHex: walletIdHex, identityId: identityId)
    }

    func review(_ transition: Data) async throws -> AppTransitionReview {
        calls.append("review")
        if let reviewError { throw reviewError }
        return AppTransitionReview(
            ownerId: owner, transitionHash: AppSignRecord.hash(of: transition), signingKey: key, summary: summary)
    }

    func authorize() async throws {
        calls.append("authorize")
        try await authorization()
    }

    func sign(_ transition: Data, keyId: UInt32) async throws -> SignedAppTransition {
        calls.append("sign \(keyId)")
        if let signError { throw signError }
        whileSigning()
        return SignedAppTransition(signedBytes: transition + [0xFF], transactionId: Data(repeating: 9, count: 32))
    }

    func submit(_ signed: Data, mayHaveBeenSent: Bool, scope: AppSignScope) async throws -> AppTransitionOutcome {
        guard self.scope(on: network) == scope else { return .notSent }
        calls.append("submit")
        submitted.append((signed, mayHaveBeenSent))
        await whileSubmitting()
        if let submitError { throw submitError }
        return outcomes.isEmpty ? .confirmed : outcomes.removeFirst()
    }

    func refresh(identity identityId: Data) async { refreshed.append(identityId) }
    func name(ofIdentity identityId: Data) -> String? { identityId == Self.other ? "bob" : nil }
    func keys(ofIdentity identityId: Data) -> [UInt32: AppSignIdentityKey] { identityKeys }
    func activate(identity identityId: Data) { self.identityId = identityId }

    static func creditTransfer(feeIncrease: UInt16 = 0) -> ManagedPlatformWallet.ParsedStateTransition {
        summary(.creditTransfer(.init(identityId: active, recipientId: other, amount: 100_000_000)), feeIncrease: feeIncrease)
    }

    static func summary(
        _ kind: ManagedPlatformWallet.ParsedStateTransitionKind, name: String = "IdentityCreditTransfer",
        complete: Bool = true, details: String? = nil, feeIncrease: UInt16 = 0
    ) -> ManagedPlatformWallet.ParsedStateTransition {
        .init(kindName: name, ownerId: active, isSigned: false, userFeeIncrease: feeIncrease, complete: complete,
              serialized: Data([1]), details: details, kind: kind)
    }
}

@MainActor
final class AppSignServiceTests: XCTestCase {
    private var platform: FakeAppSignPlatform!
    private var defaults: UserDefaults!
    private var store: AppSignRecordStore!
    private var now = AppSignVector.now
    private var timeout: Duration = .seconds(600)

    override func setUp() async throws {
        platform = FakeAppSignPlatform()
        let suite = "AppSignServiceTests"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        store = AppSignRecordStore(defaults: defaults)
        now = AppSignVector.now
        timeout = .seconds(600)
    }

    /// A service as a new launch of the app builds it.
    private func service() -> AppSignService {
        let timeout = timeout
        return AppSignService(
            platform: platform, store: AppSignRecordStore(defaults: defaults), operationGate: DashConnectOperationGate(),
            now: { [unowned self] in now },
            makeExecutor: { AppConnectWriteExecutor(timeout: timeout, sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: $0) })
    }

    private func request(_ service: AppSignService) throws -> AppSignUri {
        try service.parse(AppSignVector.uri, carrier: .link)
    }

    private func approve(_ service: AppSignService) async throws -> AppTransitionOutcome {
        let request = try request(service)
        guard case .review(let review, let context) = try await service.open(request) else {
            XCTFail("not open to approval")
            throw AppTransitionError.invalid(message: "")
        }
        return try await service.approve(request, review: review, context: context)
    }

    private var record: AppSignRecord? {
        store.record(of: AppSignRecord.hash(of: AppSignVector.transition), scope: platform.scope(on: .testnet)!)
    }

    private func assertRefused(
        _ status: AppConnect.CallbackStatus, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("not refused", line: line)
        } catch {
            XCTAssertEqual((error as? AppConnect.Refusal)?.status, status, "\(error)", line: line)
        }
    }

    // MARK: - Reading

    func testTheHashIsTheVectorsUnsignedTransitions() {
        XCTAssertEqual(AppSignRecord.hash(of: AppSignVector.signed), AppSignVector.transactionId)
    }

    func testAnotherNetworkIsRefusedBeforeAnythingIsRead() async {
        platform.network = .mainnet
        await assertRefused(.failed) { _ = try request(service()) }
        XCTAssertEqual(platform.calls, [])
    }

    func testAMalformedAndANewerRequestAreRefusedByTheirStatus() async {
        let service = service()
        await assertRefused(.invalid) { _ = try service.parse("dashpay://sign?v=2", carrier: .link) }
        await assertRefused(.unsupported) { _ = try service.parse("dashpay://sign?v=3", carrier: .link) }
    }

    func testAnExpiredRequestIsRefusedBeforeItIsReviewed() async throws {
        let service = service()
        let request = try request(service)
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt))
        await assertRefused(.stale) { _ = try await service.open(request) }
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) - 3721)
        await assertRefused(.stale) { _ = try await service.open(request) }
        XCTAssertEqual(platform.calls, [])
    }

    func testTheSdksRefusalsKeepTheirStatus() async throws {
        let service = service()
        let request = try request(service)
        for (error, status) in [(AppTransitionError.unsupported(message: ""), AppConnect.CallbackStatus.unsupported),
                                (.invalid(message: ""), .invalid), (.notHeld(ownerId: FakeAppSignPlatform.other), .failed), (.noEligibleKey, .failed)] {
            platform.reviewError = error
            await assertRefused(status) { _ = try await service.open(request) }
        }
        platform.reviewError = AppTransitionError.readFailed(message: "")
        do {
            _ = try await service.open(request)
            XCTFail("opened")
        } catch {
            XCTAssertEqual(error as? AppTransitionError, .readFailed(message: ""))
        }
    }

    func testTheRefusalVectorsAreAnsweredWithTheirStatus() async throws {
        let service = service()
        for refusal in AppSignVector.refusals {
            platform.reviewError = refusal.status == .unsupported
                ? AppTransitionError.unsupported(message: "") : AppTransitionError.invalid(message: "")
            let request = AppSignUri(
                network: .testnet, expiresAt: AppSignVector.expiresAt, transition: try XCTUnwrap(Data(hex: refusal.transition)),
                appId: nil, callback: nil)
            await assertRefused(refusal.status) { _ = try await service.open(request) }
        }
        XCTAssertFalse(platform.calls.contains("authorize"))
    }

    func testANotHeldIdentityIsNamed() async throws {
        let service = service()
        platform.reviewError = AppTransitionError.notHeld(ownerId: FakeAppSignPlatform.other)
        do {
            _ = try await service.open(try request(service))
            XCTFail("opened")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(FakeAppSignPlatform.other.toBase58String()))
        }
    }

    func testAnotherIdentityOfTheWalletIsNamedAndNothingIsSwitched() async throws {
        platform.owner = FakeAppSignPlatform.other
        let service = service()
        let opening = try await service.open(try request(service))
        XCTAssertEqual(opening, .otherIdentity(FakeAppSignPlatform.other))
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.active)
    }

    // MARK: - Approving

    func testAnApprovalAsksThenSignsThenStoresThenSends() async throws {
        platform.whileSubmitting = { [unowned self] in
            // The bytes and that they may be out were stored before this.
            XCTAssertEqual(record?.state, .sent)
            XCTAssertEqual(record?.signedTransition, AppSignVector.transition + [0xFF])
        }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["review", "authorize", "sign 3", "submit"])
        XCTAssertEqual(platform.submitted.first?.mayHaveBeenSent, false)
        XCTAssertEqual(record?.state, .confirmed)
        XCTAssertNil(record?.signedTransition)
        XCTAssertEqual(record?.identityId, FakeAppSignPlatform.active)
        XCTAssertEqual(record?.network, "t")
    }

    func testTheExpiryIsCheckedAgainAfterThePin() async {
        platform.authorization = { [unowned self] in now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt)) }
        await assertRefused(.stale) { _ = try await approve(service()) }
        XCTAssertEqual(platform.calls, ["review", "authorize"])
        XCTAssertNil(record)
    }

    func testTheIdentityWalletAndNetworkAreCheckedAgainAfterThePin() async {
        let changes: [(FakeAppSignPlatform) -> Void] = [
            { $0.identityId = FakeAppSignPlatform.other }, { $0.walletIdHex = "bb" }, { $0.network = .mainnet },
            { $0.endpoint = "https://other.example" },
        ]
        for change in changes {
            platform = FakeAppSignPlatform()
            platform.authorization = { [unowned self] in change(platform) }
            do {
                _ = try await approve(service())
                XCTFail("signed")
            } catch {
                XCTAssertEqual(error as? AppSignService.Interruption, .changed)
            }
            XCTAssertEqual(platform.calls, ["review", "authorize"])
        }
    }

    func testAChangedKeyStopsTheApproval() async {
        platform.signError = AppTransitionError.keyChanged(currentKeyId: 7)
        do {
            _ = try await approve(service())
            XCTFail("signed")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .changed)
        }
        XCTAssertNil(record)
        XCTAssertFalse(platform.calls.contains("submit"))
    }

    func testAKeyThatDoesNotSignSendsNothing() async {
        platform.signError = AppTransitionError.signingFailed(message: "")
        do {
            _ = try await approve(service())
            XCTFail("signed")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .notSigned)
        }
        XCTAssertNil(record)
        XCTAssertFalse(platform.calls.contains("submit"))
    }

    func testTheIdentityIsReadAgainOnlyAfterAConfirmation() async throws {
        platform.outcomes = [.pending, .confirmed]
        _ = try await approve(service())
        XCTAssertEqual(platform.refreshed, [])
        let (request, found) = try await reopen()
        _ = try await service().resume(request, record: found)
        for _ in 0 ..< 100 where platform.refreshed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])
    }

    func testACancelledPinSignsNothing() async {
        platform.authorization = { throw DashConnectPlatformError.authorizationCancelled }
        do {
            _ = try await approve(service())
            XCTFail("signed")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .cancelled)
        }
        XCTAssertEqual(platform.calls, ["review", "authorize"])
        XCTAssertNil(record)
    }

    // MARK: - Outcomes

    func testWhatIsKeptAfterEachOutcome() async throws {
        let kept: [(AppTransitionOutcome, AppSignRecord.State?)] = [
            (.confirmed, .confirmed), (.pending, .sent), (.notSent, .signed), (.insufficientCredits, .signed),
            (.stale, nil), (.rejected(message: "no"), nil),
        ]
        for (outcome, state) in kept {
            try await setUp()
            platform.outcomes = [outcome]
            let result = try await approve(service())
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(record?.state, state, "\(outcome)")
        }
    }

    func testAnErrorWhileSendingLeavesTheOutcomeOpen() async throws {
        platform.submitError = URLError(.networkConnectionLost)
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(record?.state, .sent)
    }

    func testAnAnswerThatComesAfterTheWaitEndedIsStillKept() async throws {
        timeout = .milliseconds(50)
        let answered = expectation(description: "answered")
        platform.whileSubmitting = { try? await Task.sleep(for: .milliseconds(300)) }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .pending)
        Task {
            while record?.state != .confirmed { try await Task.sleep(for: .milliseconds(20)) }
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 5)
    }

    func testALateAnswerToAnEarlierSendUndoesNothingOfALaterOne() {
        var record = AppSignRecord(
            transitionHash: Data([1]), transactionId: Data([2]), identityId: Data([3]), network: "t", signedAt: now,
            signedTransition: Data([4]), state: .sent, mayHaveBeenSent: true, attempt: 2)
        XCTAssertEqual(record.settled(by: .notSent, ofAttempt: 1), record)
        XCTAssertEqual(record.settled(by: .stale, ofAttempt: 1), record)
        XCTAssertEqual(record.settled(by: .confirmed, ofAttempt: 1)?.state, .confirmed)
        record.state = .confirmed
        record.signedTransition = nil
        XCTAssertEqual(record.settled(by: .rejected(message: ""), ofAttempt: 2), record)
    }

    // MARK: - The same request again

    private func reopen() async throws -> (AppSignUri, AppSignRecord) {
        let service = service()
        let request = try request(service)
        guard case .signedBefore(let record) = try await service.open(request) else {
            XCTFail("not found")
            throw AppTransitionError.invalid(message: "")
        }
        return (request, record)
    }

    func testAPendingRequestSendsTheSameBytesAlsoAfterItsExpiry() async throws {
        platform.outcomes = [.pending, .confirmed]
        _ = try await approve(service())
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) + 1000)

        let (request, found) = try await reopen()
        let outcome = try await service().resume(request, record: found)

        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["review", "authorize", "sign 3", "submit", "submit"])
        XCTAssertEqual(platform.submitted[0].bytes, platform.submitted[1].bytes)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, true])
        XCTAssertEqual(record?.state, .confirmed)
    }

    func testAConfirmedRequestIsNeverSentAgain() async throws {
        _ = try await approve(service())
        let (request, found) = try await reopen()
        XCTAssertEqual(found.state, .confirmed)
        let outcome = try await service().resume(request, record: found)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.submitted.count, 1)
    }

    func testARequestThatWasNotSentIsSentAsTheFirstCopy() async throws {
        platform.outcomes = [.notSent, .confirmed]
        _ = try await approve(service())
        let (request, found) = try await reopen()
        _ = try await service().resume(request, record: found)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, false])
        XCTAssertEqual(platform.calls.filter { $0.hasPrefix("sign") }.count, 1)
    }

    /// Only the submission known to be the first one is told so to the SDK.
    func testAnySubmissionAfterOneThatPlatformAnsweredIsNotTheFirst() async throws {
        platform.outcomes = [.insufficientCredits, .confirmed]
        _ = try await approve(service())
        XCTAssertEqual(record?.state, .signed)
        let (request, found) = try await reopen()
        XCTAssertTrue(found.mayHaveBeenSent)
        let outcome = try await service().resume(request, record: found)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, true])
        XCTAssertEqual(Set(platform.submitted.map(\.bytes)).count, 1)
    }

    func testNotSentSaysNothingAboutAnEarlierCopy() async throws {
        platform.outcomes = [.pending, .notSent]
        _ = try await approve(service())
        let (request, found) = try await reopen()
        let outcome = try await service().resume(request, record: found)
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(record?.state, .sent)
    }

    func testAKillBetweenSigningAndSendingKeepsTheSignedBytes() async throws {
        // What `sign` leaves behind when the app dies before the first send.
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        let signed = AppSignVector.transition + [0xFF]
        XCTAssertTrue(store.insert(
            AppSignRecord(transitionHash: hash, transactionId: Data(count: 32), identityId: FakeAppSignPlatform.active,
                          network: "t", signedAt: now, signedTransition: signed, state: .signed),
            scope: platform.scope(on: .testnet)!, now: now))

        let (request, found) = try await reopen()
        XCTAssertEqual(found.state, .signed)
        let outcome = try await service().resume(request, record: found)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["submit"])
        XCTAssertEqual(platform.submitted.first?.bytes, signed)
        XCTAssertEqual(platform.submitted.first?.mayHaveBeenSent, false)
    }

    func testAKillWhileSendingLeavesTheRequestPending() async throws {
        var stored: AppSignRecord?
        platform.whileSubmitting = { [unowned self] in stored = record }
        _ = try await approve(service())
        // The state a kill inside the send leaves on disk.
        XCTAssertEqual(stored?.state, .sent)
        XCTAssertEqual(stored?.mayHaveBeenSent, true)
        XCTAssertEqual(stored?.signedTransition, AppSignVector.transition + [0xFF])
    }

    func testTwoApprovalsOfOneRequestSignOnce() async throws {
        let service = service()
        let request = try request(service)
        guard case .review(let review, let context) = try await service.open(request) else { return XCTFail("not open") }
        async let first = service.approve(request, review: review, context: context)
        async let second = service.approve(request, review: review, context: context)
        let outcomes = try await [first, second]
        XCTAssertEqual(outcomes, [.confirmed, .confirmed])
        XCTAssertEqual(platform.calls.filter { $0.hasPrefix("sign") }.count, 1)
        XCTAssertEqual(Set(platform.submitted.map(\.bytes)).count, 1)
    }

    func testARecordThatDoesNotReadStopsASecondSignature() async throws {
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        defaults.set(Data([0]), forKey: platform.scope(on: .testnet)!.storeKey + AppSignRecordStore.keyInfix + hash.hexEncodedString())
        let service = service()
        await assertRefused(.pending) { _ = try await service.open(try request(service)) }
        XCTAssertEqual(platform.calls, [])
    }

    func testARecordIsFoundOnceTheWalletIsKnown() async throws {
        _ = try await approve(service())
        platform.knowsItsWallet = false
        let service = service()
        guard case .signedBefore = try await service.open(try request(service)) else { return XCTFail("signed again") }
    }

    func testSignedBytesAreNotSentOnAnotherNetwork() async throws {
        platform.outcomes = [.pending]
        _ = try await approve(service())
        let scope = try XCTUnwrap(platform.scope(on: .testnet))
        let found = try XCTUnwrap(record)
        platform.network = .mainnet
        let outcome = await service().send(found, scope: scope)
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(platform.submitted.count, 1)
        XCTAssertEqual(record?.state, .sent)
    }

    func testARequestSignedInAnotherWalletIsNotThisWallets() async throws {
        _ = try await approve(service())
        platform.walletIdHex = "bb"
        let service = service()
        guard case .review = try await service.open(try request(service)) else { return XCTFail("found") }
    }

    func testAConfirmationOfAnEarlierSendIsTheAnswer() async throws {
        platform.outcomes = [.pending, .pending]
        _ = try await approve(service())
        let (request, found) = try await reopen()
        platform.whileSubmitting = { [unowned self] in
            // The first send is confirmed while the second one waits.
            store.update(found.transitionHash, scope: platform.scope(on: .testnet)!) { $0.settled(by: .confirmed, ofAttempt: 1) }
        }
        let outcome = try await service().resume(request, record: found)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(record?.state, .confirmed)
    }

    func testALateConfirmationAlsoReadsTheIdentityAgain() async throws {
        timeout = .milliseconds(50)
        platform.whileSubmitting = { try? await Task.sleep(for: .milliseconds(200)) }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .pending)
        for _ in 0 ..< 200 where platform.refreshed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])
    }

    func testAWipeDuringTheSignatureLeavesNothingBehind() async throws {
        platform.whileSigning = { [unowned self] in
            DashConnectStores.removeAllWallets(in: defaults)
            platform.walletIdHex = "cc"
        }
        do {
            _ = try await approve(service())
            XCTFail("stored")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .changed)
        }
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.contains(AppSignRecordStore.keyInfix) })
        XCTAssertFalse(platform.calls.contains("submit"))
    }

    /// Two devnets of one name are two chains: what was signed on one says
    /// nothing about the other, and is not sent there.
    func testADevnetReachedElsewhereIsAnotherChain() async throws {
        platform.endpoint = "https://one.example"
        platform.outcomes = [.pending]
        _ = try await approve(service())
        let scope = try XCTUnwrap(platform.scope(on: .testnet)), found = try XCTUnwrap(record)

        platform.endpoint = "https://two.example"
        XCTAssertNil(record)
        let outcome = await service().send(found, scope: scope)
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(platform.submitted.count, 1)

        platform.endpoint = "https://one.example"
        XCTAssertEqual(record?.state, .sent)
        DashConnectStores.removeAll(walletIdHex: platform.walletIdHex, in: defaults)
        XCTAssertNil(record)
    }

    // MARK: - The store

    func testAWipeReadsTheWalletFromItsOwnPlaceInTheKey() {
        let prefix = UserDefaultsDashConnectStore.keyPrefix, infix = AppSignRecordStore.keyInfix
        let other = "\(prefix)d-x.aa\(infix)y.bb\(infix)00", own = "\(prefix)d-x.aa\(infix)11"
        for key in [other, own] { defaults.set(Data(), forKey: key) }
        DashConnectStores.removeAll(walletIdHex: "aa", in: defaults)
        XCTAssertNotNil(defaults.object(forKey: other))
        XCTAssertNil(defaults.object(forKey: own))
    }

    func testAWipeTakesTheWalletsRecordsOnly() async throws {
        _ = try await approve(service())
        platform.walletIdHex = "bb"
        _ = try await approve(service())

        DashConnectStores.removeAll(walletIdHex: "aa", in: defaults)
        XCTAssertNotNil(record)
        platform.walletIdHex = "aa"
        XCTAssertNil(record)
        DashConnectStores.removeAllWallets(in: defaults)
        platform.walletIdHex = "bb"
        XCTAssertNil(record)
    }

    func testAnAnswerAfterAWipeWritesNothing() async throws {
        platform.whileSubmitting = { [unowned self] in DashConnectStores.removeAllWallets(in: defaults) }
        _ = try await approve(service())
        XCTAssertNil(record)
    }

    func testOldConfirmedRecordsAreForgottenAndOpenOnesAreNot() {
        let scope = platform.scope(on: .testnet)!
        func record(_ id: UInt8, _ state: AppSignRecord.State, daysAgo: Double) -> AppSignRecord {
            AppSignRecord(transitionHash: Data([id]), transactionId: Data(), identityId: Data(), network: "t",
                          signedAt: now.addingTimeInterval(-daysAgo * 86400), signedTransition: nil, state: state)
        }
        for old in [record(1, .confirmed, daysAgo: 31), record(2, .sent, daysAgo: 31), record(3, .confirmed, daysAgo: 29)] {
            XCTAssertTrue(store.insert(old, scope: scope, now: old.signedAt))
        }
        XCTAssertTrue(store.insert(record(4, .signed, daysAgo: 0), scope: scope, now: now))
        XCTAssertEqual((1 ... 4).map { store.record(of: Data([$0]), scope: scope) != nil }, [false, true, true, true])
    }
}
