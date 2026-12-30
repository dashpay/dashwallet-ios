import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class AppSignViewModelTests: XCTestCase {
    private var platform: FakeAppSignPlatform!
    private var defaults: UserDefaults!
    private var now = AppSignVector.now
    private var opened: [URL] = []
    private var closed = 0
    private let launch = UUID()
    private var refusals = AppSignRefusals()

    override func setUp() async throws {
        platform = FakeAppSignPlatform()
        refusals = AppSignRefusals()
        let suite = "AppSignViewModelTests"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
        now = AppSignVector.now
        opened = []
        closed = 0
    }

    private func viewModel(
        launch: UUID? = nil, timeout: Duration = .seconds(600),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(600)) }
    ) -> AppSignViewModel {
        let service = AppSignService(
            platform: platform, store: AppSignRecordStore(defaults: defaults, refusals: refusals), operationGate: DashConnectOperationGate(),
            launch: launch ?? self.launch, now: { [unowned self] in now },
            makeExecutor: { AppConnectWriteExecutor(timeout: timeout, sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: $0) })
        let viewModel = AppSignViewModel(
            platform: platform, service: service, openURL: { [unowned self] in opened.append($0) },
            now: { [unowned self] in now }, sleep: sleep)
        viewModel.onClose = { [unowned self] in closed += 1 }
        return viewModel
    }

    private func wait(
        for viewModel: AppSignViewModel, line: UInt = #line, until isReached: (AppSignViewModel) -> Bool
    ) async {
        for _ in 0 ..< 500 {
            if isReached(viewModel) { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("not reached; \(viewModel.phase)", line: line)
    }

    private func waitForResult(_ viewModel: AppSignViewModel, line: UInt = #line) async -> AppSignViewModel.Result? {
        await wait(for: viewModel, line: line) { if case .finished = $0.phase { return !$0.isApproving } else { return false } }
        guard case .finished(let result) = viewModel.phase else { return nil }
        return result
    }

    private func waitForApproval(_ viewModel: AppSignViewModel, line: UInt = #line) async -> AppSignViewModel.Approval? {
        await wait(for: viewModel, line: line) { if case .approval = $0.phase { return !$0.isApproving } else { return false } }
        guard case .approval(let approval) = viewModel.phase else { return nil }
        return approval
    }

    // MARK: - The approval

    func testARequestIsShownBeforeAnythingIsSigned() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        XCTAssertEqual(viewModel.phase, .checking)
        let approval = await waitForApproval(viewModel)
        XCTAssertEqual(approval?.identityId, FakeAppSignPlatform.active.toBase58String())
        XCTAssertEqual(approval?.key.id, 3)
        XCTAssertEqual(approval?.claimedAppId, AppSignVector.appId)
        XCTAssertEqual(viewModel.returnHost, "yap.pr")
        XCTAssertTrue(viewModel.canApprove)
        XCTAssertEqual(platform.calls, ["review"])
    }

    func testAnIncompleteSummaryIsApprovedOnlyAfterItsFieldsWereSeen() async {
        platform.summary = FakeAppSignPlatform.summary(.other, name: "MasternodeVote", complete: false, details: "MasternodeVote { vote: 1 }")
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let approval = await waitForApproval(viewModel)
        XCTAssertEqual(approval?.description.decodedFields.first?.lines, ["MasternodeVote { vote: 1 }"])
        XCTAssertFalse(viewModel.canApprove)
        viewModel.approve()
        XCTAssertFalse(viewModel.isApproving)

        viewModel.decodedFieldsWereSeen()
        XCTAssertTrue(viewModel.canApprove)
        viewModel.approve()
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result, .confirmed)
    }

    func testAnIncompleteSummaryWithoutFieldsIsNotOffered() async {
        platform.summary = FakeAppSignPlatform.summary(.other, complete: false)
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .unsupported)
    }

    func testEachOutcomeAndWhatItTellsTheApp() async {
        let outcomes: [(AppTransitionOutcome, AppSignViewModel.Result, String)] = [
            (.confirmed, .confirmed, "ok"), (.pending, .pending, "pending"), (.notSent, .notSent, "failed"), (.stale, .stale, "stale"),
            (.insufficientCredits, .insufficientCredits, "failed"), (.rejected(message: "no\u{202E}"), .rejected("no\\u{202e}"), "failed"),
        ]
        for (outcome, expected, status) in outcomes {
            try? await setUp()
            platform.outcomes = [outcome]
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(viewModel)
            viewModel.approve()
            let result = await waitForResult(viewModel)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(opened, [], "nothing opens by itself")
            viewModel.returnToApp()
            XCTAssertEqual(opened.map(\.absoluteString), ["https://yap.pr/moderation-teams/?contract=social&ac=\(status)"])
            XCTAssertEqual(closed, 1)
        }
    }

    func testACancelledPinKeepsTheRequestOnScreen() async {
        platform.authorization = { throw DashConnectPlatformError.authorizationCancelled }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        XCTAssertTrue(viewModel.isApproving)
        await wait(for: viewModel) { !$0.isApproving }
        XCTAssertTrue(viewModel.canApprove)
        XCTAssertNil(viewModel.note)
    }

    func testAFailedPinSaysSo() async {
        platform.authorization = { throw DashConnectPlatformError.authorizationFailed }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        await wait(for: viewModel) { !$0.isApproving }
        XCTAssertNotNil(viewModel.note)
        XCTAssertTrue(viewModel.canApprove)
    }

    func testAChangedKeyShowsTheRequestAnew() async {
        platform.signError = AppTransitionError.keyChanged(currentKeyId: 7)
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        platform.key = AppTransitionSigningKey(id: 7, purpose: .transfer, securityLevel: .critical, keyType: .ecdsaSecp256k1)
        viewModel.approve()
        await wait(for: viewModel) { $0.note != nil }
        let approval = await waitForApproval(viewModel)
        XCTAssertEqual(approval?.key.id, 7)
        XCTAssertFalse(platform.calls.contains("submit"))
    }

    /// The check that follows a changed key must not show the request on the
    /// network the wallet moved to in the meantime.
    func testAnotherNetworkIsRefusedWhenTheRequestIsCheckedAgain() async {
        platform.whileSigning = { [unowned self] in platform.network = .mainnet }
        platform.signError = AppTransitionError.keyChanged(currentKeyId: 7)
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        let result = await waitForResult(viewModel)
        guard case .refused(.failed, let reason) = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertTrue(reason.contains(DashConnectNetwork.testnet.displayName), reason)
        XCTAssertTrue(reason.contains(DashConnectNetwork.mainnet.displayName), reason)
        XCTAssertEqual(platform.calls.filter { $0 == "review" }.count, 1)
    }

    /// The SDK refuses a key the identity already holds, or limits that raise
    /// nothing, before the sheet offers anything and again before it signs.
    func testARequestDashPlatformWouldRefuseSignsNothingAndTheAppIsTold() async {
        let refusal = AppTransitionError.invalid(message: "identity 1 already holds the keys the update adds: [4]")
        for isRefusedAfterApproval in [false, true] {
            platform = FakeAppSignPlatform()
            platform.reviewError = isRefusedAfterApproval ? nil : refusal
            platform.signError = isRefusedAfterApproval ? refusal : nil
            opened = []
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: .link)
            if isRefusedAfterApproval {
                _ = await waitForApproval(viewModel)
                viewModel.approve()
            }
            guard case .refused(.invalid, let reason) = await waitForResult(viewModel) else { return XCTFail("\(viewModel.phase)") }
            XCTAssertEqual(reason, String(
                localized: "The wallet cannot read this request. Ask the app for a new one. If that does not help, update the wallet."))
            XCTAssertEqual(platform.calls.contains("authorize"), isRefusedAfterApproval)
            XCTAssertFalse(platform.calls.contains("submit"))
            viewModel.returnToApp()
            XCTAssertEqual(opened.map(\.query), ["contract=social&ac=invalid"])
        }
    }

    func testAKeyToTurnOffThatIsNotKnownCanBeCheckedAgain() async {
        platform.summary = FakeAppSignPlatform.summary(
            .identityUpdate(.init(identityId: FakeAppSignPlatform.active, addPublicKeys: [], disablePublicKeyIds: [4])),
            name: "IdentityUpdate")
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        await wait(for: viewModel) { $0.phase == .unreadable }
        XCTAssertFalse(viewModel.canApprove)

        platform.keysAfterRefresh = [4: AppSignIdentityKey(
            purpose: .authentication, securityLevel: .master, bounds: nil, totalBudget: nil, expiresAt: nil)]
        viewModel.check()
        let approval = await waitForApproval(viewModel)
        XCTAssertEqual(approval?.effects.involvesMasterKey, true)
    }

    func testApprovingSignsTheReviewThatIsOnScreen() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        XCTAssertEqual(platform.reviewedHashes, [])
        viewModel.approve()
        _ = await waitForResult(viewModel)
        XCTAssertEqual(platform.reviewedHashes, [AppSignRecord.hash(of: AppSignVector.transition)])
        XCTAssertEqual(platform.calls.filter { $0 == "review" }.count, 1, "not read again behind the sheet")
    }

    func testARequestThatExpiresOnScreenCanNoLongerBeApproved() async {
        let viewModel = viewModel(sleep: { _ in try await Task.sleep(for: .milliseconds(100)) })
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        try? await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(viewModel.canApprove, "the device's clock decides, not the timer")
        now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt))
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .stale)
        XCTAssertFalse(viewModel.canApprove)
    }

    func testARequestThatExpiredUnderACancelledPinIsNoLongerOffered() async {
        platform.authorization = { [unowned self] in
            now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt))
            throw DashConnectPlatformError.authorizationCancelled
        }
        let viewModel = viewModel(sleep: { try await Task.sleep(for: $0 > .zero ? .seconds(600) : .zero) })
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .stale)
    }

    /// A result can take most of a minute: the sheet lets go once the signed
    /// bytes are stored, and what comes of them is found under the same link.
    func testTheSheetMayBeClosedWhileTheRequestIsSent() async {
        let answer = AppSignTestGate()
        platform.whileSubmitting = { await answer.wait() }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        XCTAssertTrue(viewModel.isApproving)
        viewModel.close()
        XCTAssertEqual(closed, 0, "not before the request is signed and stored")

        await wait(for: viewModel) { $0.phase == .sending }
        XCTAssertFalse(viewModel.isApproving)
        viewModel.close()
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(opened, [])

        answer.open()
        let store = AppSignRecordStore(defaults: defaults, refusals: refusals)
        let hash = AppSignRecord.hash(of: AppSignVector.transition)
        for _ in 0 ..< 500 where store.record(of: hash, scope: platform.scope(on: .testnet)!)?.state != .confirmed {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let reopened = self.viewModel()
        reopened.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(reopened)
        XCTAssertEqual(result, .alreadyDone)
        XCTAssertEqual(platform.submitted.count, 1)
    }

    func testASwipeWhileTheRequestIsSentStopsNothing() async {
        let answer = AppSignTestGate()
        platform.whileSubmitting = { await answer.wait() }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        await wait(for: viewModel) { $0.phase == .sending }
        viewModel.decline(asksToReturn: false)
        answer.open()
        await wait(for: viewModel) { $0.phase == .finished(.confirmed) }
        XCTAssertEqual(opened, [])
    }

    // MARK: - Declining and the return link

    func testDecliningALinkAsksBeforeReturning() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.decline()
        XCTAssertEqual(viewModel.phase, .returning)
        XCTAssertEqual(opened, [])
        viewModel.returnToApp()
        XCTAssertEqual(opened.first?.query, "contract=social&ac=declined")
        XCTAssertEqual(platform.calls, ["review"])
    }

    /// The user declines, whatever stopped the approval, unless the key signed.
    func testGivingUpAfterAFailureDeclinesUnlessTheKeySigned() async {
        let failures: [((FakeAppSignPlatform) -> Void, String)] = [
            ({ $0.signError = AppTransitionError.signingFailed(message: "") }, "declined"),
            ({ $0.signError = AppTransitionError.readFailed(message: "") }, "declined"),
            ({ $0.authorization = { throw DashConnectPlatformError.authorizationFailed } }, "declined"),
            ({ platform in
                platform.whileSigning = { platform.contextError = AppTransitionError.readFailed(message: "") }
            }, "failed"),
        ]
        for (fail, status) in failures {
            try? await setUp()
            fail(platform)
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(viewModel)
            viewModel.approve()
            await wait(for: viewModel) { !$0.isApproving }
            XCTAssertNotNil(viewModel.note)
            viewModel.decline()
            viewModel.returnToApp()
            XCTAssertEqual(opened.first?.query, "contract=social&ac=\(status)")
        }
    }

    /// A decision after the failure was got over is a decision again.
    func testDecliningAfterACancelledPinIsADecline() async {
        platform.authorization = { throw DashConnectPlatformError.authorizationFailed }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        await wait(for: viewModel) { !$0.isApproving }
        platform.authorization = { throw DashConnectPlatformError.authorizationCancelled }
        viewModel.approve()
        await wait(for: viewModel) { !$0.isApproving }
        viewModel.decline()
        viewModel.returnToApp()
        XCTAssertEqual(opened.first?.query, "contract=social&ac=declined")
    }

    func testASwipeDeclinesAndOpensNothing() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.decline(asksToReturn: false)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(opened, [])
    }

    func testAScannedRequestNeverReturns() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .scanned)
        _ = await waitForApproval(viewModel)
        XCTAssertNil(viewModel.returnHost)
        viewModel.approve()
        _ = await waitForResult(viewModel)
        viewModel.returnToApp()
        XCTAssertEqual(opened, [])

        let declined = self.viewModel()
        platform.outcomes = []
        defaults.removePersistentDomain(forName: "AppSignViewModelTests")
        declined.receive(AppSignVector.uri, carrier: .scanned)
        _ = await waitForApproval(declined)
        declined.decline()
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(opened, [])
    }

    func testARefusedLinkReturnsOnlyWhenTheUserAsks() async {
        let viewModel = viewModel()
        viewModel.receive("dashpay://sign?v=3&cb=https%3A%2F%2Fyap.pr%2Fa", carrier: .link)
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .unsupported)
        XCTAssertEqual(viewModel.returnHost, "yap.pr")
        XCTAssertEqual(opened, [])
        viewModel.returnToApp()
        XCTAssertEqual(opened.map(\.absoluteString), ["https://yap.pr/a?ac=unsupported"])
        XCTAssertEqual(platform.calls, [])
    }

    // MARK: - Another identity

    func testTheUserSwitchesToTheIdentityTheRequestIsFor() async {
        platform.owner = FakeAppSignPlatform.other
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let scope = platform.scope(on: .testnet)!
        await wait(for: viewModel) { $0.phase == .otherIdentity(id: FakeAppSignPlatform.other, name: "bob", scope: scope) }
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.active)
        viewModel.approve()
        XCTAssertFalse(viewModel.isApproving)

        viewModel.switchIdentity()
        let approval = await waitForApproval(viewModel)
        XCTAssertEqual(approval?.identityName, "bob")
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.other)
    }

    /// The other wallet can hold an identity with the same id.
    func testASwitchChosenForAnotherWalletChangesNothingInThisOne() async {
        platform.owner = FakeAppSignPlatform.other
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let shownFor = platform.scope(on: .testnet)!
        await wait(for: viewModel) { $0.phase == .otherIdentity(id: FakeAppSignPlatform.other, name: "bob", scope: shownFor) }

        platform.walletIdHex = "another wallet"
        let current = platform.scope(on: .testnet)!
        viewModel.switchIdentity()
        await wait(for: viewModel) { $0.phase == .otherIdentity(id: FakeAppSignPlatform.other, name: "bob", scope: current) }
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.active)
    }

    private static func shortId(_ id: String) -> String { DashConnectIdentifierFormatting.truncateMiddle(id) }

    func testARequestForAnIdentityOfAnotherWalletNamesBoth() async {
        platform.identityId = FakeAppSignPlatform.other
        platform.profiles = [FakeAppSignPlatform.active: AppSignProfile(username: "alice")]
        platform.reviewError = AppTransitionError.notHeld(ownerId: FakeAppSignPlatform.active)
        for (carrier, returned) in [(AppSignCarrier.link, ["https://yap.pr/moderation-teams/?contract=social&ac=failed"]), (.scanned, [])] {
            opened = []
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: carrier)
            await wait(for: viewModel) {
                $0.phase == .notInWallet(.init(requested: "alice", active: "bob", host: "yap.pr"))
            }
            viewModel.returnToApp()
            XCTAssertEqual(opened.map(\.absoluteString), returned)
        }

        // Without a name, a short id stands for it.
        platform.profiles = [:]
        platform.identityId = Data(repeating: 7, count: 32)
        let unnamed = viewModel()
        unnamed.receive(AppSignVector.uri, carrier: .link)
        await wait(for: unnamed) {
            $0.phase == .notInWallet(.init(
                requested: Self.shortId(FakeAppSignPlatform.active.toBase58String()),
                active: Self.shortId(Data(repeating: 7, count: 32).toBase58String()), host: "yap.pr"))
        }
    }

    func testAWalletWithoutAnIdentityIsToldWhichOneToUse() async {
        platform.identityId = nil
        platform.reviewError = AppTransitionError.notHeld(ownerId: FakeAppSignPlatform.active)
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        guard case .refused(.failed, let text)? = await waitForResult(viewModel) else { return XCTFail("not refused") }
        XCTAssertTrue(text.contains(FakeAppSignPlatform.active.toBase58String()))
        XCTAssertTrue(text.contains(String(localized: "Open this request in the wallet that holds this identity.")))
    }

    func testANetworkWithoutDashConnectIsUnsupported() async {
        platform.isDashConnectAvailable = false
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .unsupported)
        XCTAssertEqual(platform.calls, [])
    }

    // MARK: - Who asks and who receives

    func testTheSheetSaysWhatTheRequestClaimsAndNamesTheRecipient() async {
        platform.profiles = [FakeAppSignPlatform.other: AppSignProfile(username: "bob", isContact: true)]
        for carrier in [AppSignCarrier.link, .scanned] {
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: carrier)
            let approval = await waitForApproval(viewModel)
            XCTAssertEqual(approval?.claimedHost, "yap.pr")
            XCTAssertEqual(approval?.carrier, carrier)
            await wait(for: viewModel) { $0.profiles[FakeAppSignPlatform.other]?.isContact == true }
        }
    }

    // MARK: - The PIN

    func testARequestCountsAsAPaymentAndARiskyOneTakesThePin() async {
        let transfer = viewModel()
        transfer.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(transfer)
        transfer.approve()
        _ = await waitForResult(transfer)
        XCTAssertEqual(platform.authorized, [.payment(duffs: 100_000 + 20_000)], "with its estimated fee")

        try? await setUp()
        platform.summary = FakeAppSignPlatform.summary(.dataContractUpdate(.init(
            contractId: FakeAppSignPlatform.other, ownerId: FakeAppSignPlatform.active, documentTypeNames: ["post"])), details: "x")
        let update = viewModel()
        update.receive(AppSignVector.uri, carrier: .link)
        let approval = await waitForApproval(update)
        XCTAssertEqual(approval?.effects.risk.level, .high)
        update.approve()
        _ = await waitForResult(update)
        XCTAssertEqual(platform.authorized, [.pin])
    }

    // MARK: - Topping up

    /// The transfer sends 0.001 DASH.
    private func shortOfBalance(_ balance: UInt64 = 60_000_000) async -> AppSignViewModel {
        platform.balance = balance
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        return viewModel
    }

    func testOneApprovalTopsUpThenSigns() async {
        let viewModel = await shortOfBalance()
        guard case .approval(let approval) = viewModel.phase, let funding = approval.funding else { return XCTFail("not short") }
        XCTAssertEqual(funding.shortfallCredits, 100_000_000 + approval.effects.estimatedFeeCredits - 60_000_000)
        XCTAssertEqual(funding.options.map(\.id), [.core, .shielded])
        viewModel.topUpSource = .shielded
        viewModel.approve()
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result, .confirmed)
        XCTAssertEqual(platform.calls, ["review", "authorize", "topUp", "sign 3", "submit"])
        XCTAssertEqual(platform.topUps.map(\.source), [.shielded])
        XCTAssertEqual(platform.authorized, [.payment(duffs: 100_000 + 20_000 + platform.topUps[0].amountDuffs)])
        XCTAssertTrue(viewModel.hasToppedUp)
    }

    /// The link started the app, and a balance was still syncing.
    func testABalanceThatCanPayLaterIsOfferedThen() async {
        platform.balance = 60_000_000
        platform.payingBalances = []
        let viewModel = viewModel(sleep: { try await Task.sleep(for: $0 == .seconds(3) ? .milliseconds(5) : .seconds(600)) })
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        XCTAssertFalse(viewModel.canApprove)
        platform.payingBalances = [.platform, .core]
        await wait(for: viewModel) { $0.canApprove }
        XCTAssertEqual(viewModel.topUpSource, .platform)
        viewModel.topUpSource = .core
        platform.payingBalances = [.core, .shielded]
        await wait(for: viewModel) {
            guard case .approval(let approval) = $0.phase else { return false }
            return approval.funding?.options.map(\.id) == [.core, .shielded]
        }
        XCTAssertEqual(viewModel.topUpSource, .core, "the choice stays while it can pay")
    }

    func testNothingIsSignedWithoutTheTopUp() async {
        for (outcome, text) in [(AppSignTopUpOutcome.failed("no coins"), "no coins"), (.unconfirmed, "may still arrive")] {
            try? await setUp()
            platform.topUpOutcome = outcome
            let viewModel = await shortOfBalance()
            viewModel.approve()
            await wait(for: viewModel) { $0.note != nil && !$0.isApproving }
            XCTAssertTrue(viewModel.note?.contains(text) == true, viewModel.note ?? "")
            guard case .approval = viewModel.phase else { return XCTFail("the request is still open") }
            XCTAssertFalse(platform.calls.contains("sign 3"))
        }
    }

    private static let quick: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0 == .seconds(3) ? .milliseconds(5) : .seconds(600))
    }

    /// The balance is read again after a failure: the same money is not moved twice.
    func testAFailureAfterTheTopUpDoesNotOfferItAgain() async {
        for error in [AppTransitionError.readFailed(message: ""), .signingFailed(message: "")] {
            try? await setUp()
            platform.signError = error
            platform.whileToppingUp = { [unowned self] in platform.balance = 1_000_000_000 }
            let viewModel = await shortOfBalance()
            viewModel.approve()
            await wait(for: viewModel) { $0.note != nil && !$0.isApproving }
            XCTAssertTrue(viewModel.note?.contains(AppSignViewModel.toppedUpText) == true, viewModel.note ?? "")
            guard case .approval(let approval) = viewModel.phase else { return XCTFail("\(viewModel.phase)") }
            XCTAssertNil(approval.funding)

            platform.signError = nil
            viewModel.approve()
            let result = await waitForResult(viewModel)
            XCTAssertEqual(result, .confirmed)
            XCTAssertEqual(platform.topUps.count, 1)
        }
    }

    /// A node that is behind still shows the old balance.
    func testATopUpThatDoesNotShowYetIsNotSuggestedAgain() async {
        platform.balance = 60_000_000
        platform.signError = AppTransitionError.readFailed(message: "")
        let viewModel = viewModel(sleep: Self.quick)
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        await wait(for: viewModel) { $0.note != nil && !$0.isApproving }
        XCTAssertNil(viewModel.topUpSource)
        XCTAssertFalse(viewModel.canApprove)
        platform.balance = 1_000_000_000
        await wait(for: viewModel) { $0.canApprove }
        XCTAssertNil(viewModel.topUp)
    }

    /// Also on the next sheet, and after the app was killed.
    func testATopUpWithoutAResultIsRememberedForTheRequest() async {
        platform.topUpOutcome = .unconfirmed
        let first = await shortOfBalance()
        first.approve()
        await wait(for: first) { $0.note != nil && !$0.isApproving }

        let second = await shortOfBalance()
        XCTAssertNotNil(second.note)
        XCTAssertNil(second.topUpSource)
        XCTAssertFalse(second.canApprove)
        second.topUpSource = .core
        XCTAssertTrue(second.canApprove, "another one is the user's own choice")

        DashConnectStores.removeAll(walletIdHex: platform.walletIdHex, in: defaults, refusals: refusals)
        let wiped = await shortOfBalance()
        XCTAssertNil(wiped.note)
        XCTAssertEqual(wiped.topUpSource, .core)
    }

    /// The first top-up may still arrive, or did: the second one moved nothing.
    func testAFailedSecondTopUpKeepsWhatIsKnownOfTheFirst() async {
        let store = AppSignRecordStore(defaults: defaults, refusals: refusals)
        let (hash, scope) = (AppSignRecord.hash(of: AppSignVector.transition), platform.scope(on: .testnet)!)
        for earlier in [AppSignEarlierTopUp.unconfirmed, .arrived] {
            store.setEarlierTopUp(earlier, for: hash, scope: scope)
            let viewModel = await shortOfBalance()
            let warning = viewModel.note
            XCTAssertNotNil(warning)
            platform.topUpOutcome = .failed("no coins")
            platform.whileToppingUp = {
                XCTAssertEqual(store.earlierTopUp(for: hash, scope: scope), .unconfirmed, "what a kill would leave")
            }
            viewModel.topUpSource = .core
            viewModel.approve()
            await wait(for: viewModel) { $0.note?.contains("no coins") == true && !$0.isApproving }
            XCTAssertTrue(viewModel.note?.contains(warning ?? "-") == true, viewModel.note ?? "")
            XCTAssertNil(viewModel.topUpSource, "nothing is suggested again")
            XCTAssertFalse(viewModel.canApprove)
            XCTAssertEqual(store.earlierTopUp(for: hash, scope: scope), earlier)
        }
    }

    func testARequestThatExpiresDuringTheTopUpIsNotSigned() async {
        let viewModel = await shortOfBalance()
        platform.whileToppingUp = { [unowned self] in now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt)) }
        viewModel.approve()
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result?.status, .stale)
        XCTAssertFalse(platform.calls.contains("sign 3"))
        XCTAssertTrue(viewModel.hasToppedUp, "the sheet says that the credits stay")
    }

    func testWithoutABalanceThatCanPayTheAmountIsNotApproved() async {
        platform.payingBalances = []
        let short = await shortOfBalance()
        XCTAssertNil(short.topUp)
        XCTAssertFalse(short.canApprove)

        // Short of the estimated fee alone: Platform has the last word.
        let nearly = await shortOfBalance(100_000_000)
        XCTAssertTrue(nearly.canApprove)
        platform.payingBalances = [.core]
        let choice = await shortOfBalance(100_000_000)
        XCTAssertNil(choice.topUpSource, "nothing is moved that may not be needed")
        XCTAssertTrue(choice.canApprove)
        choice.topUpSource = .core
        XCTAssertNotNil(choice.topUp)

        // A balance that cannot be read says nothing.
        platform.balance = nil
        let unknown = viewModel()
        unknown.receive(AppSignVector.uri, carrier: .link)
        let approval = await waitForApproval(unknown)
        XCTAssertNil(approval?.funding)
        XCTAssertTrue(unknown.canApprove)
    }

    // MARK: - Trying again

    func testAReadThatFailedCanBeTriedAgain() async {
        platform.reviewError = AppTransitionError.readFailed(message: "")
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        await wait(for: viewModel) { $0.phase == .unreadable }
        viewModel.returnToApp()
        XCTAssertEqual(opened, [], "the request is not answered yet")
        platform.reviewError = nil
        viewModel.check()
        _ = await waitForApproval(viewModel)
    }

    func testCheckingAgainSendsTheSameBytes() async {
        platform.outcomes = [.pending, .confirmed]
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        _ = await waitForResult(viewModel)
        viewModel.sendAgain()
        await wait(for: viewModel) { $0.phase == .finished(.confirmed) }
        XCTAssertEqual(Set(platform.submitted.map(\.bytes)).count, 1)
        XCTAssertEqual(platform.calls.filter { $0.hasPrefix("sign") }.count, 1)
        viewModel.sendAgain()
        XCTAssertEqual(viewModel.phase, .finished(.confirmed))
    }

    func testReopeningAConfirmedRequestSaysItIsDone() async {
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        _ = await waitForResult(first)

        let second = viewModel()
        second.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(second)
        XCTAssertEqual(result, .alreadyDone)
        XCTAssertEqual(result?.status, .ok)
        XCTAssertEqual(platform.submitted.count, 1)
    }

    func testReopeningAPendingRequestSendsItAgainAndOneNeverSentWaits() async {
        platform.outcomes = [.pending, .confirmed]
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        _ = await waitForResult(first)
        let second = viewModel()
        second.receive(AppSignVector.uri, carrier: .link)
        let resumed = await waitForResult(second)
        XCTAssertEqual(resumed, .confirmed)

        try? await setUp()
        platform.outcomes = [.notSent, .confirmed]
        let third = viewModel()
        third.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(third)
        third.approve()
        _ = await waitForResult(third)
        let fourth = viewModel()
        fourth.receive(AppSignVector.uri, carrier: .link)
        let waiting = await waitForResult(fourth)
        XCTAssertEqual(waiting, .notSent)
        XCTAssertEqual(platform.submitted.count, 1, "the link alone sends nothing that never left")
        fourth.sendAgain()
        await wait(for: fourth) { $0.phase == .finished(.confirmed) }
    }

    func testReopeningARequestTheBalanceCouldNotPaySaysSo() async {
        platform.outcomes = [.insufficientCredits]
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        _ = await waitForResult(first)
        let second = viewModel()
        second.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(second)
        XCTAssertEqual(result, .insufficientCredits)
        XCTAssertEqual(platform.submitted.count, 1)
    }

    /// The SDK answers "pending" to a copy that may be out, whatever a node says.
    func testTryingAgainWhileStillShortOffersTheTopUpAgain() async {
        platform.answer = { $0 ? .pending : .insufficientCredits }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        let first = await waitForResult(viewModel)
        XCTAssertEqual(first, .insufficientCredits)
        viewModel.sendAgain()
        let second = await waitForResult(viewModel)
        XCTAssertEqual(second, .insufficientCredits)
        XCTAssertEqual(platform.submitted.count, 2)
        viewModel.returnToApp()
        XCTAssertEqual(opened.first?.query, "contract=social&ac=failed")
    }

    /// It may still pay for the request, or be paid twice.
    func testATopUpThatMayStillArriveIsNamedWhenTheBalanceIsTooLow() async {
        let store = AppSignRecordStore(defaults: defaults, refusals: refusals)
        let (hash, scope) = (AppSignRecord.hash(of: AppSignVector.transition), platform.scope(on: .testnet)!)
        for (last, isKept) in [(AppTransitionOutcome.confirmed, false), (.stale, false), (.pending, true)] {
            try? await setUp()
            store.setEarlierTopUp(.unconfirmed, for: hash, scope: scope)
            platform.outcomes = [.insufficientCredits, last]
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(viewModel)
            viewModel.approve()
            let result = await waitForResult(viewModel)
            XCTAssertEqual(result, .insufficientCredits)
            XCTAssertTrue(viewModel.mayGetEarlierTopUp)
            let reopened = self.viewModel()
            reopened.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForResult(reopened)
            XCTAssertTrue(reopened.mayGetEarlierTopUp)
            viewModel.sendAgain()
            _ = await waitForResult(viewModel)
            XCTAssertEqual(store.earlierTopUp(for: hash, scope: scope), isKept ? .unconfirmed : nil, "\(last)")
        }

        // A second one that arrived does not settle the first.
        try? await setUp()
        store.setEarlierTopUp(.unconfirmed, for: hash, scope: scope)
        platform.outcomes = [.insufficientCredits]
        let viewModel = await shortOfBalance()
        viewModel.topUpSource = .core
        viewModel.approve()
        _ = await waitForResult(viewModel)
        XCTAssertEqual(platform.topUps.count, 1)
        XCTAssertTrue(viewModel.mayGetEarlierTopUp)
    }

    /// The same identity id on another chain or in another wallet is not the
    /// one whose balance was too low.
    func testNoTopUpIsOfferedOnceTheWalletOrItsChainChanged() async {
        let changes: [(FakeAppSignPlatform) -> Void] = [{ $0.endpoint = "https://other" }, { $0.walletIdHex = "bb" }]
        for change in changes {
            try? await setUp()
            platform.outcomes = [.insufficientCredits]
            platform.whileSubmitting = { [unowned self] in change(platform) }
            let viewModel = viewModel()
            viewModel.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(viewModel)
            viewModel.approve()
            await wait(for: viewModel) { $0.phase == .unreadable }
        }
    }

    func testABalanceTooLowOnANetworkTheWalletLeftSaysSo() async {
        platform.outcomes = [.insufficientCredits]
        platform.whileSubmitting = { [unowned self] in platform.network = .mainnet }
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        guard case .refused(.failed, let reason) = await waitForResult(viewModel) else { return XCTFail("not refused") }
        XCTAssertTrue(reason.contains(DashConnectNetwork.mainnet.displayName), reason)
    }

    /// The top-up button is of the active identity.
    func testATopUpOfAnotherIdentityAsksToSwitchFirst() async {
        platform.outcomes = [.insufficientCredits, .insufficientCredits]
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        let result = await waitForResult(first)
        XCTAssertEqual(result, .insufficientCredits)

        platform.identityId = FakeAppSignPlatform.other
        let asked = AppSignViewModel.Phase.otherIdentity(
            id: FakeAppSignPlatform.active, name: nil, scope: platform.scope(on: .testnet)!)
        // From the sheet that is still open, after trying again.
        first.sendAgain()
        await wait(for: first) { $0.phase == asked }
        // And from the same link.
        let second = viewModel()
        second.receive(AppSignVector.uri, carrier: .link)
        await wait(for: second) { $0.phase == asked }
        second.switchIdentity()
        let switched = await waitForResult(second)
        XCTAssertEqual(switched, .insufficientCredits)
        XCTAssertEqual(platform.identityId, FakeAppSignPlatform.active)
    }

    func testAPendingRequestIsSentAgainWhateverIdentityIsActive() async {
        platform.outcomes = [.pending, .confirmed]
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        _ = await waitForResult(first)
        platform.identityId = FakeAppSignPlatform.other
        let second = viewModel()
        second.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(second)
        XCTAssertEqual(result, .confirmed)
    }

    func testARecordOfAnotherLaunchIsNotCalledUnsent() async {
        platform.outcomes = [.notSent, .confirmed]
        let first = viewModel()
        first.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(first)
        first.approve()
        _ = await waitForResult(first)
        let second = viewModel(launch: UUID())
        second.receive(AppSignVector.uri, carrier: .link)
        let result = await waitForResult(second)
        XCTAssertEqual(result, .pending)
        XCTAssertEqual(platform.submitted.count, 1)
        second.sendAgain()
        await wait(for: second) { $0.phase == .finished(.confirmed) }
        XCTAssertEqual(platform.submitted.last?.mayHaveBeenSent, true)
    }

    /// The refusal comes after the wait for it ended, and takes the record
    /// along.
    func testALateRefusalIsShownWhenTheUserChecksAgain() async {
        let cases: [(AppTransitionOutcome, AppSignViewModel.Result, String)] = [
            (.stale, .stale, "stale"), (.rejected(message: "no"), .rejected("no"), "failed"),
        ]
        for (outcome, expected, status) in cases {
            try? await setUp()
            platform.outcomes = [outcome]
            let answer = AppSignTestGate()
            platform.whileSubmitting = { await answer.wait() }
            let viewModel = viewModel(timeout: .milliseconds(50))
            viewModel.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(viewModel)
            viewModel.approve()
            let result = await waitForResult(viewModel)
            XCTAssertEqual(result, .pending)

            answer.open()
            let store = AppSignRecordStore(defaults: defaults, refusals: refusals)
            let hash = AppSignRecord.hash(of: AppSignVector.transition)
            for _ in 0 ..< 500 where store.record(of: hash, scope: platform.scope(on: .testnet)!) != nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            viewModel.sendAgain()
            let checked = await waitForResult(viewModel)
            XCTAssertEqual(checked, expected)

            XCTAssertEqual(platform.submitted.count, 1)
            viewModel.returnToApp()
            XCTAssertEqual(opened.first?.query, "contract=social&ac=\(status)")
        }
    }

    /// The waiting sheet says that it may be closed, and that opening the
    /// request again shows the result: also when that is a refusal.
    func testALateRefusalIsShownWhenTheRequestIsOpenedAgain() async {
        let cases: [(AppTransitionOutcome, AppSignViewModel.Result, String)] = [
            (.stale, .stale, "stale"), (.rejected(message: "no"), .rejected("no"), "failed"),
        ]
        for (outcome, expected, status) in cases {
            try? await setUp()
            platform.outcomes = [outcome]
            let answer = AppSignTestGate()
            platform.whileSubmitting = { await answer.wait() }
            var first: AppSignViewModel? = viewModel(timeout: .milliseconds(50))
            first?.receive(AppSignVector.uri, carrier: .link)
            _ = await waitForApproval(first!)
            first?.approve()
            let result = await waitForResult(first!)
            XCTAssertEqual(result, .pending)
            first?.close()
            XCTAssertEqual(closed, 1)
            first = nil

            answer.open()
            let store = AppSignRecordStore(defaults: defaults, refusals: refusals)
            let hash = AppSignRecord.hash(of: AppSignVector.transition)
            for _ in 0 ..< 500 where store.record(of: hash, scope: platform.scope(on: .testnet)!) != nil {
                try? await Task.sleep(for: .milliseconds(10))
            }
            now = Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) + 60)
            let second = viewModel()
            second.receive(AppSignVector.uri, carrier: .link)
            let found = await waitForResult(second)
            XCTAssertEqual(found, expected)
            XCTAssertEqual(platform.submitted.count, 1)
            XCTAssertEqual(platform.calls.filter { $0 == "review" }.count, 1)
            second.returnToApp()
            XCTAssertEqual(opened.first?.query, "contract=social&ac=\(status)")
        }
    }

    func testCheckingAPendingRequestThatCannotBeReadLeavesItPending() async {
        platform.outcomes = [.pending]
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(viewModel)
        viewModel.approve()
        _ = await waitForResult(viewModel)
        platform.contextError = AppTransitionError.readFailed(message: "")
        viewModel.sendAgain()
        let result = await waitForResult(viewModel)
        XCTAssertEqual(result, .pending)
    }

    // MARK: - Another request

    func testANewcomerIsRefusedWhileARequestIsOnScreen() async {
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        let shown = await waitForApproval(viewModel)
        viewModel.receive("dashpay://sign?v=3", carrier: .link)
        XCTAssertEqual(viewModel.phase, shown.map(AppSignViewModel.Phase.approval))
        XCTAssertEqual(viewModel.shownNote, ConnectionsViewModel.anotherRequestArrivedText)

        let declined = self.viewModel()
        declined.receive(AppSignVector.uri, carrier: .link)
        _ = await waitForApproval(declined)
        declined.receive("dashpay://sign?v=3", carrier: .link)
        declined.decline()
        XCTAssertNil(declined.shownNote, "the refusal of the newcomer goes with the decision")

        viewModel.dismissNote()
        XCTAssertNil(viewModel.shownNote)
        viewModel.approve()
        _ = await waitForResult(viewModel)
        viewModel.receive("dashpay://sign?v=3", carrier: .link)
        XCTAssertEqual(viewModel.phase, .finished(.confirmed), "also once the first has its answer")
        XCTAssertEqual(viewModel.shownNote, ConnectionsViewModel.anotherRequestArrivedText)
    }

    /// Two links after one unlock: the second comes before the first is read.
    func testARefusalThatComesWhileTheRequestIsReadIsStillSaidOnceItShows() async {
        platform.balance = 60_000_000
        AppSignRecordStore(defaults: defaults, refusals: refusals).setEarlierTopUp(
            .unconfirmed, for: AppSignRecord.hash(of: AppSignVector.transition), scope: platform.scope(on: .testnet)!)
        let viewModel = viewModel()
        viewModel.receive(AppSignVector.uri, carrier: .link)
        viewModel.receive(AppSignVector.uri, carrier: .link)
        XCTAssertEqual(viewModel.phase, .checking)
        _ = await waitForApproval(viewModel)
        XCTAssertNotNil(viewModel.note)
        XCTAssertEqual(viewModel.shownNote, ConnectionsViewModel.anotherRequestArrivedText + "\n" + (viewModel.note ?? ""))
    }

    /// Whoever wrote the request chose the website, and a name is anyone's.
    func testNoWebsiteOrNameBecomesALink() {
        let request = AppSignViewModel.NotInWallet(requested: "www.a.pr", active: "*b*.dash", host: "www.yap.pr")
        let view = AppSignNotInWalletView(request: request, returnHost: nil, note: nil, onReturn: {}, onClose: {})
        let shown = AppSignNotInWalletView.emphasized(view.text)
        XCTAssertTrue(shown.runs.allSatisfy { $0.link == nil })
        let bold = shown.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(shown[$0.range].characters) }
        XCTAssertEqual(Set(bold), ["www.a.pr", "*b*.dash"])
        XCTAssertTrue(String(shown.characters).contains("www.yap.pr"))
        XCTAssertFalse(String(shown.characters).contains("\u{E000}"))
    }

    func testTheExpiryInWords() {
        let text = AppSignViewModel.expiryText(now.addingTimeInterval(54 * 60), now: now)
        XCTAssertTrue(text.contains("54"), text)
        XCTAssertFalse(AppSignViewModel.expiryText(now.addingTimeInterval(-60), now: now).contains("ago"))
    }
}
