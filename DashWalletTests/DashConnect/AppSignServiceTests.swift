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
    /// Runs inside `sign`, before it answers or fails.
    var whileSigning: () -> Void = {}
    /// The identity the transition is for.
    var owner = FakeAppSignPlatform.active
    var key = AppTransitionSigningKey(id: 3, purpose: .transfer, securityLevel: .critical, keyType: .ecdsaSecp256k1)
    var summary = FakeAppSignPlatform.creditTransfer()
    var reviewError: Error?
    var signError: Error?
    var submitError: Error?
    var outcomes: [AppTransitionOutcome] = []
    /// Answers in place of `outcomes`, by whether an earlier copy may be out.
    var answer: ((_ mayHaveBeenSent: Bool) -> AppTransitionOutcome)?
    var authorization: () async throws -> Void = {}
    private(set) var authorized: [AppSignAuthorization] = []
    var isDashConnectAvailable = true
    /// The credits of the identity; `nil` when they cannot be read.
    var balance: UInt64? = 1_000_000_000_000
    /// The balances that can pay any top-up.
    var payingBalances: [ChainNetwork] = [.core, .shielded]
    var topUpOutcome = AppSignTopUpOutcome.toppedUp
    var whileToppingUp: () -> Void = {}
    private(set) var topUps: [AppSignTopUp] = []
    var profiles: [Data: AppSignProfile] = [:]
    private(set) var history: [String] = []
    /// Runs inside `submit`, before it answers.
    var whileSubmitting: () async -> Void = {}
    var identityKeys: [UInt32: AppSignIdentityKey] = [:]

    private(set) var calls: [String] = []
    private(set) var refreshed: [Data] = []
    private(set) var refreshedScopes: [AppSignScope] = []
    var refreshError: Error?
    private(set) var reviewedHashes: [Data] = []
    private(set) var submitted: [(bytes: Data, mayHaveBeenSent: Bool)] = []

    /// Whether a wallet is known before the SDK runs.
    var knowsItsWallet = true
    /// The identity's keys once it was read again.
    var keysAfterRefresh: [UInt32: AppSignIdentityKey]?

    func scope(on network: DashConnectNetwork) -> AppSignScope? {
        guard knowsItsWallet else { return nil }
        return AppSignScope(
            storeKey: "\(UserDefaultsDashConnectStore.keyPrefix)\(network.rawValue).\(walletIdHex)", endpoint: endpoint)
    }

    func openedScope(on network: DashConnectNetwork) async throws -> AppSignScope {
        if let contextError { throw contextError }
        knowsItsWallet = true
        return scope(on: network)!
    }

    func context() async throws -> AppSignContext {
        if let contextError { throw contextError }
        knowsItsWallet = true
        return AppSignContext(network: network, scope: scope(on: network)!, walletIdHex: walletIdHex, identityId: identityId)
    }

    func review(_ transition: Data) async throws -> AppTransitionReview {
        calls.append("review")
        if let reviewError { throw reviewError }
        return AppTransitionReview(
            ownerId: owner, transitionHash: AppSignRecord.hash(of: transition), signingKey: key, summary: summary)
    }

    func owner(of transition: Data) -> Data? { owner }

    func isAvailable() async throws -> Bool { isDashConnectAvailable }

    func balance(ofIdentity identityId: Data) async throws -> UInt64 {
        guard let balance else { throw AppTransitionError.readFailed(message: "") }
        return balance
    }

    func shieldFee(actions: Int) -> UInt64? { nil }

    func topUpOptions(netCredits: UInt64) async -> [AppSignTopUpOption] {
        payingBalances.map { .init(topUp: AppSignTopUp(from: $0, netCredits: netCredits), balanceDuffs: 1_000_000_000) }
    }

    func topUp(identity identityId: Data, with topUp: AppSignTopUp, scope: AppSignScope) async -> AppSignTopUpOutcome {
        calls.append("topUp")
        topUps.append(topUp)
        whileToppingUp()
        return topUpOutcome
    }

    func profile(ofIdentity identityId: Data) async -> AppSignProfile { profiles[identityId] ?? AppSignProfile() }

    func recordInHistory(_ signed: Data, transactionId: Data, scope: AppSignScope) { history.append("recorded") }

    func settleInHistory(transactionId: Data, as state: AppSignRecord.State) { history.append(state.rawValue) }

    func authorize(_ authorization: AppSignAuthorization) async throws {
        calls.append("authorize")
        authorized.append(authorization)
        try await self.authorization()
    }

    func sign(_ transition: Data, keyId: UInt32, reviewedHash: Data) async throws -> SignedAppTransition {
        calls.append("sign \(keyId)")
        reviewedHashes.append(reviewedHash)
        whileSigning()
        if let signError { throw signError }
        return SignedAppTransition(signedBytes: transition + [0xFF], transactionId: Data(repeating: 9, count: 32))
    }

    func submit(_ signed: Data, mayHaveBeenSent: Bool, scope: AppSignScope) async throws -> AppTransitionOutcome {
        guard self.scope(on: network) == scope else { return .notSent }
        calls.append("submit")
        submitted.append((signed, mayHaveBeenSent))
        await whileSubmitting()
        if let submitError { throw submitError }
        if let answer { return answer(mayHaveBeenSent) }
        return outcomes.isEmpty ? .confirmed : outcomes.removeFirst()
    }

    func refresh(identity identityId: Data, scope: AppSignScope) async throws {
        refreshed.append(identityId)
        refreshedScopes.append(scope)
        if let refreshError { throw refreshError }
        if let keysAfterRefresh { identityKeys = keysAfterRefresh }
    }

    func name(ofIdentity identityId: Data) -> String? { identityId == Self.other ? "bob" : nil }
    func keys(ofIdentity identityId: Data) -> [UInt32: AppSignIdentityKey] { identityKeys }
    func activate(identity identityId: Data, scope: AppSignScope) {
        guard self.scope(on: network) == scope else { return }
        self.identityId = identityId
    }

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

/// Holds back what waits at it until it is opened, also when that is
/// cancelled, as a submit is once the wait for it ended.
@MainActor
final class AppSignTestGate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

@MainActor
final class AppSignServiceTests: XCTestCase {
    private var platform: FakeAppSignPlatform!
    private var defaults: UserDefaults!
    private var store: AppSignRecordStore!
    private var now = AppSignVector.now
    private var timeout: Duration = .seconds(600)
    /// The launch of the app that a new service belongs to.
    private var launch = UUID()
    private var refusals = AppSignRefusals()

    override func setUp() async throws {
        platform = FakeAppSignPlatform()
        let suite = "AppSignServiceTests"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        refusals = AppSignRefusals()
        store = AppSignRecordStore(defaults: defaults, refusals: refusals)
        now = AppSignVector.now
        timeout = .seconds(600)
    }

    /// A service that shares only what is stored with those before it.
    private func service() -> AppSignService {
        let timeout = timeout
        return AppSignService(
            platform: platform, store: AppSignRecordStore(defaults: defaults, refusals: refusals), operationGate: DashConnectOperationGate(),
            launch: launch, now: { [unowned self] in now },
            makeExecutor: { AppConnectWriteExecutor(timeout: timeout, sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: $0) })
    }

    private func request(_ service: AppSignService) throws -> AppSignUri {
        try service.parse(AppSignVector.uri, carrier: .link)
    }

    private func approve(_ service: AppSignService) async throws -> AppTransitionOutcome {
        let request = try request(service)
        guard case .review(let review, let context, _) = try await service.open(request) else {
            XCTFail("not open to approval")
            throw AppTransitionError.invalid(message: "")
        }
        return try await service.approve(request, review: review, context: context, as: .init(authorization: .pin))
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

    /// The wallet can start on another network than the one it was on when
    /// the link came in.
    func testTheNetworkIsComparedAgainOnceTheWalletRuns() async throws {
        let service = service()
        let request = try request(service)
        platform.network = .mainnet
        await assertRefused(.failed) { _ = try await service.open(request) }
        XCTAssertEqual(platform.calls, [])
    }

    /// Right after a cold start no wallet is known yet: a request signed
    /// before must not read as merely expired.
    func testAnExpiredRequestSignedBeforeIsFoundOnceTheWalletIsKnown() async throws {
        platform.outcomes = [.pending]
        _ = try await approve(service())
        let calls = platform.calls
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) + 60)
        platform.knowsItsWallet = false
        let service = service()
        guard case .signedBefore(let found, _) = try await service.open(try request(service)) else { return XCTFail("signed again") }
        XCTAssertEqual(found.state, .sent)
        XCTAssertEqual(platform.calls, calls, "nothing is read from Platform for it")
    }

    // MARK: - A top-up made before

    private final class UnwritableDefaults: UserDefaults {
        var isWritable = false
        override func synchronize() -> Bool { isWritable && super.synchronize() }
    }

    /// Without the stored record, only this keeps a second top-up from being suggested.
    func testATopUpIsForgottenOnlyOnceTheSignedRequestIsStored() throws {
        let suite = "AppSignUnwritable"
        let defaults = try XCTUnwrap(UnwritableDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let store = AppSignRecordStore(defaults: defaults, refusals: AppSignRefusals())
        let scope = platform.scope(on: .testnet)!
        let record = AppSignRecord(
            transitionHash: Data(repeating: 1, count: 32), transactionId: Data(repeating: 2, count: 32),
            identityId: FakeAppSignPlatform.active, network: "t", signedAt: now, signedTransition: Data([1]), state: .signed)
        store.setEarlierTopUp(.arrived, for: record.transitionHash, scope: scope)
        XCTAssertFalse(store.insert(record, scope: scope, now: now))
        XCTAssertEqual(store.earlierTopUp(for: record.transitionHash, scope: scope), .arrived)
        defaults.isWritable = true
        XCTAssertTrue(store.insert(record, scope: scope, now: now))
        XCTAssertNil(store.earlierTopUp(for: record.transitionHash, scope: scope))
    }

    /// The money could be moved twice: after a kill nothing would tell of the first time.
    func testNoTopUpStartsThatCouldNotBeRemembered() async throws {
        let suite = "AppSignUnwritable"
        let defaults = try XCTUnwrap(UnwritableDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let store = AppSignRecordStore(defaults: defaults, refusals: AppSignRefusals())
        let service = AppSignService(
            platform: platform, store: store, operationGate: DashConnectOperationGate(), now: { [unowned self] in now })
        let request = try request(service)
        guard case .review(let review, let context, _) = try await service.open(request) else { return XCTFail("not open") }
        do {
            _ = try await service.approve(
                request, review: review, context: context,
                as: .init(authorization: .pin, topUp: AppSignTopUp(from: .core, netCredits: 50_000_000)))
            XCTFail("approved")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .notStored)
        }
        XCTAssertEqual(platform.calls, ["review", "authorize"], "nothing was paid or signed")
        XCTAssertNil(store.earlierTopUp(for: review.transitionHash, scope: context.scope))
    }

    // MARK: - Keys to turn off

    private static let transferKey = AppSignIdentityKey(
        purpose: .transfer, securityLevel: .critical, bounds: nil, totalBudget: nil, expiresAt: nil)

    private func turnOffKeyFour() {
        platform.summary = FakeAppSignPlatform.summary(
            .identityUpdate(.init(identityId: FakeAppSignPlatform.active, addPublicKeys: [], disablePublicKeyIds: [4])),
            name: "IdentityUpdate")
    }

    func testAKeyToTurnOffThatIsNotKnownIsReadFromPlatform() async throws {
        turnOffKeyFour()
        platform.keysAfterRefresh = [4: Self.transferKey]
        let service = service()
        guard case .review(_, _, let keys) = try await service.open(try request(service)) else { return XCTFail("not open") }
        XCTAssertEqual(keys, [4: Self.transferKey])
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])
    }

    /// Its limits may have been raised on another device.
    func testAKnownKeyToTurnOffIsShownAsPlatformHasItNow() async throws {
        turnOffKeyFour()
        func key(budget: UInt64) -> AppSignIdentityKey {
            AppSignIdentityKey(purpose: .authentication, securityLevel: .high, bounds: nil, totalBudget: budget, expiresAt: nil)
        }
        platform.identityKeys = [4: key(budget: 1)]
        platform.keysAfterRefresh = [4: key(budget: 2)]
        let service = service()
        guard case .review(_, _, let keys) = try await service.open(try request(service)) else { return XCTFail("not open") }
        XCTAssertEqual(keys, [4: key(budget: 2)])
    }

    func testAKnownKeyToTurnOffIsNotOfferedWhenPlatformCannotBeRead() async throws {
        turnOffKeyFour()
        platform.identityKeys = [4: Self.transferKey]
        platform.refreshError = URLError(.networkConnectionLost)
        let service = service()
        do {
            _ = try await service.open(try request(service))
            XCTFail("offered")
        } catch {
            XCTAssertNil(error as? AppConnect.Refusal, "may be tried again")
        }
    }

    /// They may have been raised on another device.
    func testTheLimitsAKeyHasNowAreReadFromPlatform() async throws {
        let limits = Data(hex: "170012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e0907010100000000")!
        platform.summary = FakeAppSignPlatform.summary(.other, name: "IdentityKeyLimitsUpdate", complete: false, details: "x")
        func key(budget: UInt64?) -> [UInt32: AppSignIdentityKey] {
            [7: .init(purpose: .authentication, securityLevel: .high, bounds: nil, totalBudget: budget, expiresAt: budget)]
        }
        let request = AppSignUri(
            network: .testnet, expiresAt: AppSignVector.expiresAt, transition: limits, appId: nil, callback: nil)
        platform.identityKeys = key(budget: 1)
        platform.keysAfterRefresh = key(budget: 4)
        guard case .review(_, _, let read) = try await service().open(request) else { return XCTFail("not open") }
        XCTAssertEqual(read, key(budget: 4))
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])

        platform.refreshError = AppTransitionError.readFailed(message: "")
        guard case .review(_, _, let stored) = try await service().open(request) else { return XCTFail("still offered") }
        XCTAssertEqual(stored, key(budget: nil), "what it is for is known, its limits now are not")
        platform.identityKeys = [:]
        guard case .review(_, _, let unknown) = try await service().open(request) else { return XCTFail("still offered") }
        XCTAssertEqual(unknown, [:])
    }

    func testNothingIsReadAgainForAnotherRequest() async throws {
        let service = service()
        guard case .review = try await service.open(try request(service)) else { return XCTFail("not open") }
        XCTAssertEqual(platform.refreshed, [])
    }

    func testAKeyToTurnOffThatStaysUnknownIsNotOffered() async throws {
        turnOffKeyFour()
        let service = service()
        do {
            _ = try await service.open(try request(service))
            XCTFail("offered")
        } catch {
            guard case AppTransitionError.readFailed = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])
    }

    // MARK: - The SDK's refusals

    func testTheSdksRefusalsKeepTheirStatus() async throws {
        let service = service()
        let request = try request(service)
        for (error, status) in [(AppTransitionError.unsupported(message: ""), AppConnect.CallbackStatus.unsupported),
                                (.invalid(message: ""), .invalid), (.noEligibleKey, .failed)] {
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

    /// Only that what the SDK says of each vector becomes its status. That it
    /// says so of the bytes is tested in the SDK.
    func testTheSdksAnswerToEachRefusalVectorBecomesItsStatus() async throws {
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
        let opening = try await service.open(try request(service))
        XCTAssertEqual(opening, .notInWallet(FakeAppSignPlatform.other, active: FakeAppSignPlatform.active))

        platform.identityId = nil
        await assertRefused(.failed) { _ = try await service.open(try request(service)) }
    }

    func testAnotherIdentityOfTheWalletIsNamedAndNothingIsSwitched() async throws {
        platform.owner = FakeAppSignPlatform.other
        let service = service()
        let opening = try await service.open(try request(service))
        XCTAssertEqual(opening, .otherIdentity(FakeAppSignPlatform.other, platform.scope(on: .testnet)!))
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.active)
    }

    /// Missing keys are added to the active identity: the switch leads to one,
    /// the refusal does not.
    func testAnotherIdentityWithoutAKeyIsNamedBeforeTheKeyIsMissed() async throws {
        platform.owner = FakeAppSignPlatform.other
        platform.reviewError = AppTransitionError.noEligibleKey
        let service = service()
        let opening = try await service.open(try request(service))
        XCTAssertEqual(opening, .otherIdentity(FakeAppSignPlatform.other, platform.scope(on: .testnet)!))

        platform.identityId = FakeAppSignPlatform.other
        await assertRefused(.failed) { _ = try await service.open(try request(service)) }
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

    func testTheIdentityAndWalletAreCheckedAgainAfterThePin() async {
        let changes: [(FakeAppSignPlatform) -> Void] = [
            { $0.identityId = FakeAppSignPlatform.other }, { $0.walletIdHex = "bb" },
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

    func testAnotherNetworkAfterThePinIsRefusedAsOne() async {
        platform.authorization = { [unowned self] in platform.network = .mainnet }
        await assertRefused(.failed) { _ = try await approve(service()) }
        XCTAssertEqual(platform.calls, ["review", "authorize"])
    }

    /// The SDK reads Platform before it signs, which takes time.
    func testARequestThatExpiresWhileItIsSignedIsDropped() async {
        platform.whileSigning = { [unowned self] in now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt)) }
        await assertRefused(.stale) { _ = try await approve(service()) }
        XCTAssertEqual(platform.calls, ["review", "authorize", "sign 3"])
        XCTAssertNil(record)
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.hasSuffix(AppSignRecordStore.keySuffix) })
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

    /// The SDK compares what it signs with what was shown, so it has to get
    /// the hash of that very review and not one of the bytes at hand.
    func testTheHashOfTheShownReviewReachesTheSignature() async throws {
        let service = service()
        let request = try request(service)
        guard case .review(let review, let context, _) = try await service.open(request) else { return XCTFail("not open") }
        let shown = AppTransitionReview(
            ownerId: review.ownerId, transitionHash: Data(repeating: 0x5A, count: 32), signingKey: review.signingKey,
            summary: review.summary)
        _ = try await service.approve(request, review: shown, context: context, as: .init(authorization: .pin))
        XCTAssertEqual(platform.reviewedHashes, [shown.transitionHash])
        XCTAssertNotEqual(shown.transitionHash, AppSignRecord.hash(of: request.transition))
    }

    func testBytesThatAreNotTheShownOnesAreRefused() async {
        platform.signError = AppTransitionError.invalid(message: "")
        await assertRefused(.invalid) { _ = try await approve(service()) }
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
        let (scope, found) = try await reopen()
        _ = try await service().resume(found, scope: scope)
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
        let answer = AppSignTestGate()
        platform.whileSubmitting = { await answer.wait() }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .pending)
        answer.open()
        Task {
            while record?.state != .confirmed { try await Task.sleep(for: .milliseconds(20)) }
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 5)
    }

    func testAnAnswerToAnEarlierSendIsPendingWhileALaterOneMayBeOut() async throws {
        for answer in [AppTransitionOutcome.notSent, .insufficientCredits, .stale, .rejected(message: "no")] {
            try await setUp()
            let (first, second) = (AppSignTestGate(), AppSignTestGate())
            platform.outcomes = [answer, .confirmed]
            platform.whileSubmitting = { [unowned self] in await (platform.submitted.count == 1 ? first : second).wait() }
            let approval = Task { try await approve(service()) }
            try await waitForSubmits(1)
            let (scope, found) = try await reopen()
            let resend = Task { try await service().resume(found, scope: scope) }
            try await waitForSubmits(2)

            first.open()
            let early = try await approval.value
            XCTAssertEqual(early, .pending, "\(answer)")
            XCTAssertEqual(record?.state, .sent)
            second.open()
            let late = try await resend.value
            XCTAssertEqual(late, .confirmed)
        }
    }

    private func waitForSubmits(_ count: Int) async throws {
        for _ in 0 ..< 500 where platform.submitted.count < count { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(platform.submitted.count, count)
    }

    func testALateAnswerToAnEarlierSendUndoesNothingOfALaterOne() {
        var record = AppSignRecord(
            transitionHash: Data([1]), transactionId: Data([2]), identityId: Data([3]), network: "t", signedAt: now,
            signedTransition: Data([4]), state: .sent, attempt: 2)
        var first = record
        first.attempt = 1
        XCTAssertEqual(record.settled(by: .notSent, of: first, in: launch), record)
        XCTAssertEqual(record.settled(by: .stale, of: first, in: launch), record)
        XCTAssertEqual(record.settled(by: .confirmed, of: first, in: launch)?.state, .confirmed)
        XCTAssertNil(record.settled(by: .stale, of: record, in: launch))
        let sent = record
        record.state = .confirmed
        record.signedTransition = nil
        XCTAssertEqual(record.settled(by: .rejected(message: ""), of: sent, in: launch), record)
    }

    // MARK: - The same request again

    private func reopen() async throws -> (AppSignScope, AppSignRecord) {
        let service = service()
        let request = try request(service)
        guard case .signedBefore(let record, let scope) = try await service.open(request) else {
            XCTFail("not found")
            throw AppTransitionError.invalid(message: "")
        }
        return (scope, record)
    }

    func testAPendingRequestSendsTheSameBytesAlsoAfterItsExpiry() async throws {
        platform.outcomes = [.pending, .confirmed]
        _ = try await approve(service())
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) + 1000)

        let (scope, found) = try await reopen()
        let outcome = try await service().resume(found, scope: scope)

        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["review", "authorize", "sign 3", "submit", "submit"])
        XCTAssertEqual(platform.submitted[0].bytes, platform.submitted[1].bytes)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, true])
        XCTAssertEqual(record?.state, .confirmed)
    }

    func testAConfirmedRequestIsNeverSentAgain() async throws {
        _ = try await approve(service())
        let (scope, found) = try await reopen()
        XCTAssertEqual(found.state, .confirmed)
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.submitted.count, 1)
    }

    func testARequestThatWasNotSentIsSentAsTheFirstCopy() async throws {
        platform.outcomes = [.notSent, .confirmed]
        _ = try await approve(service())
        let (scope, found) = try await reopen()
        _ = try await service().resume(found, scope: scope)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, false])
        XCTAssertEqual(platform.calls.filter { $0.hasPrefix("sign") }.count, 1)
    }

    /// No copy can land after a proved refusal for the balance, so the next
    /// answer is read as one to a first copy.
    func testABalanceTooLowLeavesNoCopyOut() async throws {
        platform.outcomes = [.insufficientCredits, .confirmed]
        _ = try await approve(service())
        XCTAssertEqual(record?.state, .signed)
        let (scope, found) = try await reopen()
        XCTAssertEqual(found.lacksCredits, true)
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, false])
        XCTAssertEqual(Set(platform.submitted.map(\.bytes)).count, 1)
    }

    /// A device restored from a backup made before the send holds a record
    /// that says nothing left: only the launch that knows it is believed.
    func testARecordOfAnotherLaunchMayHaveBeenSent() async throws {
        for isRestarted in [false, true] {
            try await setUp()
            platform.outcomes = [.notSent, .notSent]
            _ = try await approve(service())
            if isRestarted { launch = UUID() }
            let (scope, found) = try await reopen()
            XCTAssertEqual(service().mayHaveBeenSent(found), isRestarted)
            let outcome = try await service().resume(found, scope: scope)
            XCTAssertEqual(platform.submitted.map(\.mayHaveBeenSent), [false, isRestarted])
            XCTAssertEqual(outcome, isRestarted ? .pending : .notSent)
        }
    }

    /// While its result is not known, the wallet does not change the identity
    /// by itself, but not for good: a request can stay pending for ever.
    func testAnApprovedRequestIsOpenUntilItsResultIsKnownForAnHourAtMost() async throws {
        let scope = platform.scope(on: .testnet)!
        func isOpen(_ identityId: Data = FakeAppSignPlatform.active) -> Bool {
            store.hasOpenRequest(ofIdentity: identityId, scope: scope, now: now)
        }
        platform.whileSubmitting = { XCTAssertTrue(isOpen(), "while it is sent") }
        platform.outcomes = [.pending, .pending, .confirmed]
        _ = try await approve(service())
        XCTAssertTrue(isOpen())
        XCTAssertFalse(isOpen(FakeAppSignPlatform.other))
        now += 59 * 60
        XCTAssertTrue(isOpen())
        _ = try await service().resume(try await reopen().1, scope: scope)
        now += 59 * 60
        XCTAssertTrue(isOpen(), "counted from the last time it was sent")
        now += 2 * 60
        XCTAssertFalse(isOpen())
        _ = try await service().resume(try await reopen().1, scope: scope)
        XCTAssertFalse(isOpen(), "confirmed")
    }

    /// Two devnets of one name are two chains.
    func testARequestIsOpenOnItsOwnDevnetOnly() async throws {
        platform.network = .testnet
        platform.endpoint = "https://one"
        let scope = platform.scope(on: .testnet)!
        platform.outcomes = [.pending]
        _ = try await approve(service())
        XCTAssertTrue(store.hasOpenRequest(ofIdentity: FakeAppSignPlatform.active, scope: scope, now: now))
        for endpoint in ["https://two", nil] {
            let other = AppSignScope(storeKey: scope.storeKey, endpoint: endpoint)
            XCTAssertFalse(store.hasOpenRequest(ofIdentity: FakeAppSignPlatform.active, scope: other, now: now))
        }
    }

    func testNotSentSaysNothingAboutAnEarlierCopy() async throws {
        platform.outcomes = [.pending, .notSent]
        _ = try await approve(service())
        let (scope, found) = try await reopen()
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .pending)
        XCTAssertEqual(record?.state, .sent)
    }

    func testAKillBetweenSigningAndSendingKeepsTheSignedBytes() async throws {
        // What `sign` leaves behind when the app dies before the first send.
        // The next launch cannot tell it from a copy restored from a backup.
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        let signed = AppSignVector.transition + [0xFF]
        XCTAssertTrue(store.insert(
            AppSignRecord(transitionHash: hash, transactionId: Data(count: 32), identityId: FakeAppSignPlatform.active,
                          network: "t", signedAt: now, signedTransition: signed, state: .signed, neverSentIn: launch),
            scope: platform.scope(on: .testnet)!, now: now))

        launch = UUID()
        let (scope, found) = try await reopen()
        XCTAssertEqual(found.state, .signed)
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["submit"])
        XCTAssertEqual(platform.submitted.first?.bytes, signed)
        XCTAssertEqual(platform.submitted.first?.mayHaveBeenSent, true)
    }

    func testAKillWhileSendingLeavesTheRequestPending() async throws {
        var stored: AppSignRecord?
        platform.whileSubmitting = { [unowned self] in stored = record }
        _ = try await approve(service())
        // The state a kill inside the send leaves on disk.
        XCTAssertEqual(stored?.state, .sent)
        XCTAssertNotNil(stored)
        XCTAssertNil(stored?.neverSentIn)
        XCTAssertEqual(stored?.signedTransition, AppSignVector.transition + [0xFF])
    }

    /// What is on disk at the first hand-over, read by a wallet that shares
    /// nothing with the one that wrote it.
    func testARequestIsFoundInTheFileAKillLeaves() async throws {
        // The system writes the file of a store when it sees fit, and sooner
        // for one that was not just written.
        let suite = "AppSignServiceTests.\(UUID().uuidString)", restarted = suite + ".restarted"
        defaults = UserDefaults(suiteName: suite)
        defer { for name in [suite, restarted] { UserDefaults.standard.removePersistentDomain(forName: name) } }
        let file = URL.libraryDirectory.appending(path: "Preferences/\(suite).plist")
        var left: Data?
        platform.whileSubmitting = {
            for _ in 0 ..< 6000 where left == nil {
                if let data = try? Data(contentsOf: file),
                   let stored = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let key = stored.keys.first(where: { $0.hasSuffix(AppSignRecordStore.keySuffix) }),
                   let value = stored[key] as? Data,
                   (try? PropertyListDecoder().decode(AppSignRecord.self, from: value))?.state == .sent {
                    left = data
                } else {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }
        }
        _ = try await approve(service())
        let stored = try PropertyListSerialization.propertyList(from: try XCTUnwrap(left), format: nil) as? [String: Any]

        defaults = UserDefaults(suiteName: restarted)
        defaults.setPersistentDomain(try XCTUnwrap(stored), forName: restarted)
        platform = FakeAppSignPlatform()
        let (scope, found) = try await reopen()
        XCTAssertEqual(found.state, .sent)
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(platform.calls, ["submit"], "nothing is signed again")
        XCTAssertEqual(platform.submitted.first?.bytes, AppSignVector.transition + [0xFF])
        XCTAssertEqual(platform.submitted.first?.mayHaveBeenSent, true)
    }

    func testTwoApprovalsOfOneRequestSignOnce() async throws {
        let service = service()
        let request = try request(service)
        guard case .review(let review, let context, _) = try await service.open(request) else { return XCTFail("not open") }
        async let first = service.approve(request, review: review, context: context, as: .init(authorization: .pin))
        async let second = service.approve(request, review: review, context: context, as: .init(authorization: .pin))
        let outcomes = try await [first, second]
        XCTAssertEqual(outcomes, [.confirmed, .confirmed])
        XCTAssertEqual(platform.calls.filter { $0.hasPrefix("sign") }.count, 1)
        XCTAssertEqual(Set(platform.submitted.map(\.bytes)).count, 1)
    }

    func testARecordThatDoesNotReadStopsASecondSignature() async throws {
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        defaults.set(
            Data([0]),
            forKey: "\(platform.scope(on: .testnet)!.storeKey).\(hash.hexEncodedString())\(AppSignRecordStore.keySuffix)")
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
        let (scope, found) = try await reopen()
        platform.whileSubmitting = { [unowned self] in
            // The first send is confirmed while the second one waits.
            store.update(found.transitionHash, scope: platform.scope(on: .testnet)!) { $0.settled(by: .confirmed, of: found, in: launch) }
        }
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(record?.state, .confirmed)
    }

    func testAConfirmationOfAnEarlierSendIsTheAnswerAlsoWithoutOneToTheLastSend() async throws {
        platform.outcomes = [.pending]
        _ = try await approve(service())
        let (scope, found) = try await reopen()
        platform.whileSubmitting = { [unowned self] in
            store.update(found.transitionHash, scope: platform.scope(on: .testnet)!) { $0.settled(by: .confirmed, of: found, in: launch) }
        }
        platform.submitError = URLError(.networkConnectionLost)
        let outcome = try await service().resume(found, scope: scope)
        XCTAssertEqual(outcome, .confirmed)
    }

    func testALateConfirmationAlsoReadsTheIdentityAgain() async throws {
        timeout = .milliseconds(50)
        let answer = AppSignTestGate()
        platform.whileSubmitting = { await answer.wait() }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .pending)
        answer.open()
        for _ in 0 ..< 200 where platform.refreshed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(platform.refreshed, [FakeAppSignPlatform.active])
    }

    func testALateConfirmationReadsTheIdentityForTheWalletThatSigned() async throws {
        let scope = platform.scope(on: .testnet)!
        platform.whileSubmitting = { [unowned self] in platform.walletIdHex = "bb" }
        _ = try await approve(service())
        for _ in 0 ..< 200 where platform.refreshed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(platform.refreshedScopes, [scope])
    }

    /// Both signatures are of one transition with one nonce: the request is
    /// done, and saying anything else would have the user ask for it again.
    func testAConfirmationOfASignatureBeforeAWipeIsAlsoOneOfTheNext() async throws {
        platform.whileSubmitting = { [unowned self] in
            platform.whileSubmitting = {}
            DashConnectStores.removeAllWallets(in: defaults, refusals: refusals)
            now = now.addingTimeInterval(5)
            platform.outcomes = [.pending, .confirmed]
            _ = try? await approve(service())
        }
        let outcome = try await approve(service())
        XCTAssertEqual(outcome, .confirmed)
        XCTAssertEqual(record?.state, .confirmed)
    }

    func testAWipeDuringTheSignatureLeavesNothingBehind() async throws {
        platform.whileSigning = { [unowned self] in
            DashConnectStores.removeAllWallets(in: defaults, refusals: refusals)
            platform.walletIdHex = "cc"
        }
        do {
            _ = try await approve(service())
            XCTFail("stored")
        } catch {
            XCTAssertEqual(error as? AppSignService.Interruption, .changed)
        }
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.hasSuffix(AppSignRecordStore.keySuffix) })
        XCTAssertFalse(platform.calls.contains("submit"))
    }

    /// Ends the first approval with `outcome` and opens the request again.
    private func openAfter(_ outcome: AppTransitionOutcome) async throws -> AppSignService.Opening {
        platform.outcomes = [outcome]
        _ = try await approve(service())
        let service = service()
        return try await service.open(try request(service))
    }

    func testARefusalIsOfItsWalletAndNetworkOnly() async throws {
        let refused = try await openAfter(.stale)
        XCTAssertEqual(refused, .refusedBefore(.stale))
        let changes: [(FakeAppSignPlatform) -> Void] = [{ $0.walletIdHex = "bb" }, { $0.endpoint = "https://other.example" }]
        for change in changes {
            platform = FakeAppSignPlatform()
            change(platform)
            let service = service()
            guard case .review = try await service.open(try request(service)) else { return XCTFail("seen elsewhere") }
        }
        XCTAssertNil(store.refusal(of: AppSignRecord.hash(of: AppSignVector.transition), scope: platform.scope(on: .mainnet)!))
    }

    func testARefusalIsFoundAfterTheExpiryAndReadsNothing() async throws {
        platform.outcomes = [.rejected(message: "no")]
        _ = try await approve(service())
        let calls = platform.calls
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) + 60)
        platform.knowsItsWallet = false
        let service = service()
        let opening = try await service.open(try request(service))
        XCTAssertEqual(opening, .refusedBefore(.rejected(message: "no")))
        XCTAssertEqual(platform.calls, calls)
    }

    func testAWipeTakesTheRefusalsOfItsWallet() async throws {
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        _ = try await openAfter(.stale)
        platform.walletIdHex = "bb"
        _ = try await openAfter(.stale)
        let other = platform.scope(on: .testnet)!
        platform.walletIdHex = "aa"
        let own = platform.scope(on: .testnet)!

        DashConnectStores.removeAll(walletIdHex: "aa", in: defaults, refusals: refusals)
        XCTAssertNil(store.refusal(of: hash, scope: own))
        XCTAssertEqual(store.refusal(of: hash, scope: other), .stale)
        DashConnectStores.removeAllWallets(in: defaults, refusals: refusals)
        XCTAssertNil(store.refusal(of: hash, scope: other))
    }

    /// A sheet that was already open can still sign it anew.
    func testANewSignatureReplacesTheRefusal() async throws {
        let service = service()
        let request = try request(service)
        guard case .review(let review, let context, _) = try await service.open(request) else { return XCTFail("not open") }
        platform.outcomes = [.stale, .pending]
        _ = try await approve(self.service())
        _ = try await service.approve(request, review: review, context: context, as: .init(authorization: .pin))
        XCTAssertEqual(record?.state, .sent)
        XCTAssertNil(store.refusal(of: AppSignRecord.hash(of: AppSignVector.transition), scope: context.scope))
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
        DashConnectStores.removeAll(walletIdHex: platform.walletIdHex, in: defaults, refusals: refusals)
        XCTAssertNil(record)
    }

    /// A wallet that was wiped and set up again signs the request anew while
    /// the first copy is still waited for.
    func testAnAnswerToASignatureBeforeAWipeSettlesNothingOfTheNextOne() async throws {
        platform.outcomes = [.notSent, .pending]
        platform.whileSubmitting = { [unowned self] in
            platform.whileSubmitting = {}
            DashConnectStores.removeAllWallets(in: defaults, refusals: refusals)
            now = now.addingTimeInterval(5)
            platform.outcomes = [.pending, .notSent]
            let second = try? await approve(service())
            XCTAssertEqual(second, .pending)
        }
        _ = try await approve(service())
        XCTAssertEqual(platform.submitted.count, 2)
        XCTAssertEqual(record?.state, .sent)
        XCTAssertNil(record?.neverSentIn)
    }

    /// The wallet or the chain changed after the record was found. What the
    /// other one has of the request, sent or not, does not take its place.
    func testARecordOfAnotherWalletOrChainDoesNotTakeThePlaceOfTheOneFound() async throws {
        let changes: [(FakeAppSignPlatform) -> Void] = [{ $0.walletIdHex = "bb" }, { $0.endpoint = "https://other.example" }]
        for change in changes {
            for outcome in [AppTransitionOutcome.notSent, .confirmed] {
                try await setUp()
                platform.outcomes = [.pending, outcome]
                _ = try await approve(service())
                let (scope, found) = try await reopen()
                change(platform)
                now = now.addingTimeInterval(5)
                _ = try await approve(service())
                let other = record

                do {
                    let result = try await service().resume(found, scope: scope)
                    XCTFail("\(result)")
                } catch {
                    XCTAssertEqual(error as? AppSignService.Interruption, .changed)
                }
                XCTAssertEqual(platform.submitted.count, 2)
                XCTAssertEqual(record, other)
            }
        }
    }

    // MARK: - The store

    /// A devnet's name is free text: one that reads like the end of a
    /// record's key hides neither its records nor its other keys from a wipe.
    func testAWipeIsNotMisledByTheNameOfADevnet() {
        let suffix = AppSignRecordStore.keySuffix
        for devnet in ["d-x", "d-x\(suffix).y", "d-x.aa\(suffix).y", "d-x\(suffix)"] {
            func keys(_ wallet: String) -> [String] {
                let scope = "\(UserDefaultsDashConnectStore.keyPrefix)\(devnet).\(wallet)"
                return [scope, scope + UserDefaultsAppConnectIntentStore.keySuffix, "\(scope).11\(suffix)", "\(scope).22-11\(suffix)"]
            }
            for key in keys("aa") + keys("bb") { defaults.set(Data(), forKey: key) }
            DashConnectStores.removeAll(walletIdHex: "aa", in: defaults, refusals: refusals)
            for key in keys("aa") { XCTAssertNil(defaults.object(forKey: key), key) }
            for key in keys("bb") { XCTAssertNotNil(defaults.object(forKey: key), key) }
        }
    }

    func testAWipeTakesTheWalletsRecordsOnly() async throws {
        _ = try await approve(service())
        platform.walletIdHex = "bb"
        _ = try await approve(service())

        DashConnectStores.removeAll(walletIdHex: "aa", in: defaults, refusals: refusals)
        XCTAssertNotNil(record)
        platform.walletIdHex = "aa"
        XCTAssertNil(record)
        DashConnectStores.removeAllWallets(in: defaults, refusals: refusals)
        platform.walletIdHex = "bb"
        XCTAssertNil(record)
    }

    func testAnAnswerAfterAWipeWritesNothing() async throws {
        platform.whileSubmitting = { [unowned self] in DashConnectStores.removeAllWallets(in: defaults, refusals: refusals) }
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
