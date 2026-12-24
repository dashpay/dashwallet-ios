@testable import dashpay
import XCTest

/// Identity Shielded as an Internal Transfer endpoint (AC-04, AC-05, AC-14).
/// The offering is a pure function of (mode, side, store state); the view model
/// applies it to the live store and keeps the Shielded <-> Identity Shielded pair.
@MainActor
final class InternalTransferIdentityShieldedTests: XCTestCase {
    private final class ManagerToken {}

    @MainActor
    private final class FakeSDK: IdentityShieldedSDKCalling {
        func prepare(scope: IdentityShieldedScope) async throws {}
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    private typealias Offering = IdentityShieldedEndpointOffering

    private let manager = ManagerToken()
    private lazy var store = IdentityShieldedAccountStore(sdk: FakeSDK())
    private lazy var scopeA = makeScope(identity: 1, index: 0)
    private lazy var scopeB = makeScope(identity: 2, index: 1)

    private func makeScope(identity: UInt8, index: UInt32) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 7, count: 32), network: "testnet",
                              identityId: Data(repeating: identity, count: 32), identityIndex: index,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func makeModel(advanced: Bool = false) -> InternalTransferViewModel {
        InternalTransferViewModel.makeForPreview(advancedMode: advanced, identityShieldedStore: store)
    }

    /// A store in `.unknown`: scope set, the first read fails.
    private func makeUnknownStore() async {
        let failing = FailingSDK()

        store = IdentityShieldedAccountStore(sdk: failing)
        store.setScope(scopeA)
        await store.syncPassFinished()
    }

    @MainActor
    private final class FailingSDK: IdentityShieldedSDKCalling {
        struct Failure: Error {}
        func prepare(scope: IdentityShieldedScope) async throws { throw Failure() }
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            throw Failure()
        }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    private func makeAvailableStore(_ amount: UInt64) async {
        let sdk = AmountSDK(amount: amount)

        store = IdentityShieldedAccountStore(sdk: sdk)
        store.setScope(scopeA)
        await store.syncPassFinished()
    }

    @MainActor
    private final class AmountSDK: IdentityShieldedSDKCalling {
        let amount: UInt64

        init(amount: UInt64) { self.amount = amount }
        func prepare(scope: IdentityShieldedScope) async throws {}
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            .scannedThisSession(amount)
        }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    // MARK: Simple-mode source by the last known publish state

    func testAPublishedAddressOffersTheSourceInSimpleModeAlsoWhenEmpty() {
        for state in [IdentityShieldedState.available(0), .available(1)] {
            XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: state,
                                             publishState: .published), "\(state)")
        }
    }

    func testNotPublishedOrNoneKeepsFeatureOnesSourceRule() {
        for publishState in [ProfileShieldedAddressPublishState.notPublished, nil] {
            XCTAssertFalse(Offering.isOffered(on: .source, advancedMode: false, state: .available(0),
                                              publishState: publishState), "\(String(describing: publishState))")
            XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: .available(1),
                                             publishState: publishState), "\(String(describing: publishState))")
        }
    }

    func testThePublishStateChangesNeitherAdvancedModeNorTheDestinationNorNoIdentity() {
        let states: [IdentityShieldedState] = [.noIdentity, .syncing, .unknown, .held(expected: 1), .available(0)]
        for publishState in [ProfileShieldedAddressPublishState.published, .notPublished, nil] {
            for state in states {
                XCTAssertEqual(
                    Offering.isOffered(on: .source, advancedMode: true, state: state, publishState: publishState),
                    Offering.isOffered(on: .source, advancedMode: true, state: state, publishState: nil))
                for advanced in [false, true] {
                    XCTAssertEqual(
                        Offering.isOffered(on: .destination, advancedMode: advanced, state: state,
                                           publishState: publishState),
                        Offering.isOffered(on: .destination, advancedMode: advanced, state: state, publishState: nil))
                }
            }
            XCTAssertFalse(Offering.isOffered(on: .source, advancedMode: false, state: .noIdentity,
                                              publishState: publishState))
        }
    }

    func testTheModelAsksThePublishStateOfTheActiveScope() async {
        await makeAvailableStore(0)
        let model = makeModel()
        var asked: [IdentityShieldedScope] = []
        model.lastKnownPublishState = { asked.append($0); return .published }
        XCTAssertTrue(model.offersIdentityShielded(on: .source))
        XCTAssertEqual(asked, [scopeA])
        model.lastKnownPublishState = { _ in .notPublished }
        XCTAssertFalse(model.offersIdentityShielded(on: .source))
    }

    func testAnOpenScreenFollowsAChangeOfThePublishState() async {
        await makeAvailableStore(0)
        let model = makeModel()
        var publishState: ProfileShieldedAddressPublishState? = .published
        model.lastKnownPublishState = { _ in publishState }
        model.selectStandaloneSource(.identityShielded)
        XCTAssertEqual(model.transferSource, .identityShielded)

        let redraw = expectation(description: "the screen redraws on the change")
        redraw.assertForOverFulfill = false
        let watching = model.objectWillChange.sink { redraw.fulfill() }
        defer { watching.cancel() }
        publishState = .notPublished
        NotificationCenter.default.post(name: ProfileShieldedAddressPublishRecord.didChangeNotification, object: nil)
        await fulfillment(of: [redraw], timeout: 2)
        XCTAssertNotEqual(model.transferSource, .identityShielded,
                          "a selected source no longer offered is released, as when Advanced mode is turned off")
        XCTAssertFalse(model.offersIdentityShielded(on: .source))
    }

    func testTheLiveScreenRedrawsOnAChangeOfThePublishState() async throws {
        let model = InternalTransferViewModel()
        var redraws = 0
        let watching = model.objectWillChange.sink { redraws += 1 }
        defer { watching.cancel() }
        // The live screen's own sources announce their first values after it is built; wait until they are quiet.
        var quietFor = 0
        for _ in 0..<60 where quietFor < 5 {
            let before = redraws
            try await Task.sleep(nanoseconds: 50_000_000)
            quietFor = redraws == before ? quietFor + 1 : 0
        }
        XCTAssertEqual(quietFor, 5, "the live screen never went quiet")
        let before = redraws
        NotificationCenter.default.post(name: ProfileShieldedAddressPublishRecord.didChangeNotification, object: nil)
        for _ in 0..<20 where redraws == before { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertGreaterThan(redraws, before, "the screen the app builds follows the publish state too")
    }

    func testTheLiveSourceReadsTheDevicesPublishRecord() {
        let scope = IdentityShieldedScope(walletId: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
                                          network: "testnet", identityId: Data(repeating: 1, count: 32),
                                          identityIndex: 0, managerInstance: ObjectIdentifier(manager))
        let record = ProfileShieldedAddressPublishRecord(defaults: .standard)
        defer { record.clear(walletIdHex: scope.walletId.hexEncodedString()) }
        XCTAssertNil(InternalTransferViewModel.liveLastKnownPublishState(scope))
        record.setLastKnownState(.published, scope: scope)
        XCTAssertEqual(InternalTransferViewModel.liveLastKnownPublishState(scope), .published)
    }

    // MARK: AC-14 offering table (pure function)

    func testSimpleDestinationIsOfferedForEveryStateWithAnIdentity() {
        let states: [IdentityShieldedState] = [.syncing, .unknown, .available(0), .available(1), .available(900_000)]
        for state in states {
            XCTAssertTrue(Offering.isOffered(on: .destination, advancedMode: false, state: state,
                                             publishState: nil), "\(state)")
        }
    }

    func testSimpleSourceIsOfferedWhenItHoldsMoneyAnUnmovableRemainderIncluded() {
        XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: .available(1), publishState: nil))
        XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: .available(900_000),
                                         publishState: nil))
    }

    func testSimpleSourceIsOfferedWhileTheBalanceIsNotRead() {
        XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: .syncing, publishState: nil))
        XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: false, state: .unknown, publishState: nil))
    }

    func testSimpleSourceIsNotOfferedWhenKnownEmpty() {
        XCTAssertFalse(Offering.isOffered(on: .source, advancedMode: false, state: .available(0), publishState: nil))
    }

    func testAdvancedOffersBothSidesForEveryStateWithAnIdentity() {
        let states: [IdentityShieldedState] = [.syncing, .unknown, .available(0), .available(1), .available(900_000)]
        for state in states {
            XCTAssertTrue(Offering.isOffered(on: .source, advancedMode: true, state: state,
                                             publishState: nil), "source \(state)")
            XCTAssertTrue(Offering.isOffered(on: .destination, advancedMode: true, state: state,
                                             publishState: nil), "dest \(state)")
        }
    }

    // MARK: AC-04 no active identity

    func testNoIdentityOffersNeitherSideInEitherMode() {
        for advanced in [false, true] {
            for state in [IdentityShieldedState.noIdentity, .unresolved] {
                for side in [IdentityShieldedEndpointOffering.Side.source, .destination] {
                    XCTAssertFalse(Offering.isOffered(on: side, advancedMode: advanced, state: state,
                                                      publishState: .published))
                }
            }
        }
    }

    func testViewModelWithoutAnActiveIdentityOffersNeitherSide() {
        XCTAssertEqual(store.state, .unresolved)
        for advanced in [false, true] {
            let model = makeModel(advanced: advanced)
            XCTAssertFalse(model.offersIdentityShielded(on: .source))
            XCTAssertFalse(model.offersIdentityShielded(on: .destination))
        }
    }

    // MARK: Help line

    func testHelpLineOnlyForABalanceThatIsNotRead() {
        XCTAssertEqual(Offering.helpText(for: .syncing), "Syncing")
        XCTAssertEqual(Offering.helpText(for: .unknown), "Unknown")
        XCTAssertNil(Offering.helpText(for: .available(0)))
        XCTAssertNil(Offering.helpText(for: .available(5)))
        XCTAssertNil(Offering.helpText(for: .noIdentity))
    }

    // MARK: Pair rule (pure)

    func testOnlyShieldedAndIdentityShieldedArePaired() {
        let shielded = ChainNetwork.shielded

        XCTAssertTrue(Offering.isPairAllowed(source: .balance(shielded), destination: .identityShielded))
        XCTAssertTrue(Offering.isPairAllowed(source: .identityShielded, destination: .balance(shielded)))
        XCTAssertFalse(Offering.isPairAllowed(source: .balance(.core), destination: .identityShielded))
        XCTAssertFalse(Offering.isPairAllowed(source: .balance(.platform), destination: .identityShielded))
        XCTAssertFalse(Offering.isPairAllowed(source: .identityShielded, destination: .balance(.core)))
        XCTAssertFalse(Offering.isPairAllowed(source: .identityShielded, destination: .balance(.platform)))
        XCTAssertFalse(Offering.isPairAllowed(source: .identityShielded, destination: .identityShielded))
        XCTAssertFalse(Offering.isPairAllowed(source: .identity, destination: .identityShielded))
        XCTAssertFalse(Offering.isPairAllowed(source: .identityShielded, destination: .identity))
    }

    // MARK: View model on the live store

    func testViewModelFollowsTheStoreAsItPublishes() async {
        store.setScope(scopeA)
        let model = makeModel()

        XCTAssertEqual(store.state, .syncing)
        XCTAssertTrue(model.offersIdentityShielded(on: .destination))
        XCTAssertTrue(model.offersIdentityShielded(on: .source), "not read yet: offered as syncing")
        store.setScope(nil)
        XCTAssertFalse(model.offersIdentityShielded(on: .destination))
        XCTAssertFalse(model.offersIdentityShielded(on: .source))
    }

    func testViewModelSourceFollowsAKnownEmptyBalanceInSimpleModeOnly() async {
        await makeAvailableStore(0)
        XCTAssertEqual(store.state, .available(0))
        XCTAssertFalse(makeModel(advanced: false).offersIdentityShielded(on: .source))
        XCTAssertTrue(makeModel(advanced: false).offersIdentityShielded(on: .destination))
        XCTAssertTrue(makeModel(advanced: true).offersIdentityShielded(on: .source))
    }

    func testViewModelOffersSourceForAnUnmovableRemainder() async {
        await makeAvailableStore(1)
        XCTAssertTrue(makeModel(advanced: false).offersIdentityShielded(on: .source))
    }

    func testViewModelOffersSourceWhenTheLastReadFailed() async {
        await makeUnknownStore()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertTrue(makeModel(advanced: false).offersIdentityShielded(on: .source))
    }

    // MARK: SCR-04 the Identity Shielded card

    func testTheCardShowsTheReadBalance() async {
        await makeAvailableStore(5_000_000)
        let display = TransferEndpointDisplay.identityShielded(in: makeModel())
        XCTAssertEqual(display.dashBalance, 5_000, "credits shown in duffs")
    }

    func testTheCardShowsAKnownZeroAsZero() async {
        await makeAvailableStore(0)
        XCTAssertEqual(TransferEndpointDisplay.identityShielded(in: makeModel(advanced: true)).dashBalance, 0)
    }

    func testTheCardShowsNoBalanceAndTheStatusWhileTheBalanceIsNotRead() async {
        store.setScope(scopeA)
        let syncing = makeModel()
        XCTAssertNil(TransferEndpointDisplay.identityShielded(in: syncing).dashBalance)
        XCTAssertEqual(syncing.identityShieldedHelpText, "Syncing")
        await makeUnknownStore()
        let unknown = makeModel()
        XCTAssertNil(TransferEndpointDisplay.identityShielded(in: unknown).dashBalance)
        XCTAssertEqual(unknown.identityShieldedHelpText, "Unknown")
    }

    func testTheCardShowsTheStatusAsItsSubtitleWithNoBalance() async {
        // SCR-04: «subtitle «Syncing» or «Unknown», no balance»; the read balance has no subtitle.
        store.setScope(scopeA)
        let syncing = TransferEndpointCards.identityShieldedCardItem(in: makeModel(), onTap: nil)
        XCTAssertEqual(syncing.subtitle, "Syncing")
        XCTAssertFalse(syncing.showsBalance)
        XCTAssertNil(syncing.trailingView)
        await makeUnknownStore()
        let unknown = TransferEndpointCards.identityShieldedCardItem(in: makeModel(), onTap: nil)
        XCTAssertEqual(unknown.subtitle, "Unknown")
        XCTAssertFalse(unknown.showsBalance)
        await makeAvailableStore(5_000_000)
        let read = TransferEndpointCards.identityShieldedCardItem(in: makeModel(), onTap: nil)
        XCTAssertNil(read.subtitle)
        XCTAssertTrue(read.showsBalance)
        XCTAssertEqual(read.dashBalance, 5_000)
    }

    // MARK: AC-05 only the active identity's account

    func testSwitchingTheActiveIdentityPointsTheEndpointAtTheNewAccount() {
        store.setScope(scopeA)
        let model = makeModel()
        XCTAssertEqual(model.identityShieldedAccountIndex, IdentityShieldedAccountStore.accountBase + 0)
        model.selectStandaloneDestination(.identityShielded)
        store.setScope(scopeB)
        XCTAssertEqual(model.identityShieldedAccountIndex, IdentityShieldedAccountStore.accountBase + 1)
        XCTAssertEqual(model.destination, .identityShielded, "the endpoint now means the new identity's account")
        XCTAssertTrue(model.offersIdentityShielded(on: .destination))
    }

    func testNoAccountIsOfferedWithoutAScope() {
        let model = makeModel()
        XCTAssertNil(model.identityShieldedAccountIndex)
    }

    // MARK: Pair rule on the view model

    func testPickingIdentityShieldedAsDestinationForcesShieldedAsSource() {
        store.setScope(scopeA)
        let model = makeModel()
        model.selectStandaloneSource(.balance(.core))
        model.selectStandaloneDestination(.identityShielded)
        XCTAssertEqual(model.destination, .identityShielded)
        XCTAssertEqual(model.transferSource, .balance(.shielded))
    }

    func testPickingIdentityShieldedAsSourceForcesShieldedAsDestination() {
        store.setScope(scopeA)
        let model = makeModel(advanced: true)
        model.selectStandaloneSource(.balance(.core))
        model.selectStandaloneDestination(.balance(.platform))
        model.selectStandaloneSource(.identityShielded)
        XCTAssertEqual(model.transferSource, .identityShielded)
        XCTAssertEqual(model.destination, .balance(.shielded))
    }

    func testPickingAnotherBalanceReleasesIdentityShielded() {
        store.setScope(scopeA)
        let model = makeModel()
        model.selectStandaloneDestination(.identityShielded)
        model.selectStandaloneSource(.balance(.core))
        XCTAssertNotEqual(model.destination, .identityShielded)
        XCTAssertNotEqual(model.transferSource, .identityShielded)
    }

    func testSelectedIdentityShieldedIsClearedWhenTheStoreBecomesNoIdentity() {
        store.setScope(scopeA)
        let model = makeModel()
        model.selectStandaloneDestination(.identityShielded)
        store.setScope(nil)
        XCTAssertNotEqual(model.destination, .identityShielded)
        XCTAssertNotEqual(model.transferSource, .identityShielded)
        XCTAssertTrue(Offering.isPairAllowed(source: model.transferSource, destination: model.destination))
    }

    // MARK: Picking again the endpoint a side shows changes nothing (T80, AC-14, finding E10)

    private enum Setup: CaseIterable {
        case balances, shieldedToIdentityShielded, identityShieldedToShielded, toIdentity, fromIdentity
    }

    private func model(_ setup: Setup, advanced: Bool) -> InternalTransferViewModel {
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform, identityDestination: setup == .toIdentity,
            identitySource: setup == .fromIdentity, amountText: "0.01", advancedMode: advanced,
            identityShieldedStore: store)
        switch setup {
        case .balances, .toIdentity, .fromIdentity: break
        case .shieldedToIdentityShielded: model.selectStandaloneDestination(.identityShielded)
        case .identityShieldedToShielded: model.selectStandaloneSource(.identityShielded)
        }
        model.amountText = "0.01"
        return model
    }

    func testRepickingTheShownEndpointOnEitherSideInEitherModeKeepsThePairAndTheAmount() async {
        await makeAvailableStore(5_000_000_000)
        for advanced in [false, true] {
            for setup in Setup.allCases {
                let model = model(setup, advanced: advanced)
                let pair = (model.transferSource, model.destination)
                let name = "\(setup) advanced=\(advanced)"

                model.selectStandaloneSource(pair.0)
                XCTAssertEqual(model.transferSource, pair.0, name)
                XCTAssertEqual(model.destination, pair.1, "\(name): source re-pick keeps the destination")
                XCTAssertEqual(model.amountText, "0.01", "\(name): source re-pick keeps the amount")

                model.selectStandaloneDestination(pair.1)
                XCTAssertEqual(model.transferSource, pair.0, name)
                XCTAssertEqual(model.destination, pair.1, "\(name): destination re-pick keeps the source")
                XCTAssertEqual(model.amountText, "0.01", "\(name): destination re-pick keeps the amount")
            }
        }
    }

    func testADifferentPickStillChangesThePair() async {
        await makeAvailableStore(5_000_000_000)
        let model = model(.shieldedToIdentityShielded, advanced: false)
        model.selectStandaloneDestination(.balance(.core))
        XCTAssertEqual(model.destination, .balance(.core))
    }
}
