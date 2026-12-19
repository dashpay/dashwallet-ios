//
//  ProfileShieldedAutoPublishDecisionTests.swift
//  DashWalletTests
//
//  The automatic publish's decision table: each input that flips the result,
//  and the first-match order between them.
//

@testable import dashpay
import SwiftDashSDK
import XCTest

final class ProfileShieldedAutoPublishDecisionTests: XCTestCase {
    private typealias Decision = ProfileShieldedAutoPublishDecision

    private let manager = NSObject()

    private func scope(_ network: Network = .testnet) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data([1]), network: IdentityShieldedScope.networkKey(network),
                              identityId: Data([2]), identityIndex: 0, managerInstance: ObjectIdentifier(manager))
    }

    /// Every input set so that the table reaches `publish`.
    private func publishable() -> Decision.Inputs {
        Decision.Inputs(scope: scope(), isMarked: false, hasRegisteredUsername: true, isReady: true,
                        isProfileOpen: false, isAnotherWriteInFlight: false, hasUnconfirmedMark: false,
                        isReading: false, isRetryNotDue: false, isAttemptUsed: false, isReadBackPending: false)
    }

    private func decide(_ change: (inout Decision.Inputs) -> Void) -> Decision.Result {
        var inputs = publishable()
        change(&inputs)
        return Decision.decide(inputs)
    }

    // MARK: - Each row alone

    func testAllClearPublishes() {
        XCTAssertEqual(Decision.decide(publishable()), .publish)
    }

    func testNoScopeSkips() {
        XCTAssertEqual(decide { $0.scope = nil }, .skip(.noScope))
    }

    func testEveryNetworkButTestnetSkips() {
        for network in [Network.mainnet, .devnet, .regtest] {
            XCTAssertEqual(decide { $0.scope = scope(network) }, .skip(.notTestnet), "\(network)")
        }
    }

    func testMarkSkips() {
        XCTAssertEqual(decide { $0.isMarked = true }, .skip(.marked))
    }

    func testNoRegisteredUsernameWaits() {
        XCTAssertEqual(decide { $0.hasRegisteredUsername = false }, .wait(.noUsername))
    }

    func testNotReadyWaits() {
        XCTAssertEqual(decide { $0.isReady = false }, .wait(.notReady))
    }

    func testOpenProfileWaits() {
        XCTAssertEqual(decide { $0.isProfileOpen = true }, .wait(.profileOpen))
    }

    func testAnotherWriteWaits() {
        XCTAssertEqual(decide { $0.isAnotherWriteInFlight = true }, .wait(.anotherWrite))
    }

    func testUnconfirmedMarkWaits() {
        XCTAssertEqual(decide { $0.hasUnconfirmedMark = true }, .wait(.unconfirmedMark))
    }

    func testReadInFlightWaits() {
        XCTAssertEqual(decide { $0.isReading = true }, .wait(.reading))
    }

    func testRetryNotDueWaits() {
        XCTAssertEqual(decide { $0.isRetryNotDue = true }, .wait(.retryNotDue))
    }

    func testUsedAttemptWithReadBackPendingReadsBack() {
        XCTAssertEqual(decide { $0.isAttemptUsed = true; $0.isReadBackPending = true }, .readBack)
    }

    func testUsedAttemptSkips() {
        XCTAssertEqual(decide { $0.isAttemptUsed = true }, .skip(.attemptUsed))
    }

    func testReadBackPendingWithoutUsedAttemptStillPublishes() {
        XCTAssertEqual(decide { $0.isReadBackPending = true }, .publish)
    }

    // MARK: - First match wins

    func testNoScopeComesFirst() {
        XCTAssertEqual(decide {
            $0.scope = nil; $0.isMarked = true; $0.isReady = false; $0.isAttemptUsed = true
        }, .skip(.noScope))
    }

    func testNotTestnetComesBeforeTheMark() {
        XCTAssertEqual(decide { $0.scope = scope(.mainnet); $0.isMarked = true }, .skip(.notTestnet))
    }

    func testMarkComesBeforeEveryWait() {
        XCTAssertEqual(decide {
            $0.isMarked = true; $0.hasRegisteredUsername = false; $0.isReady = false; $0.isProfileOpen = true
            $0.isAnotherWriteInFlight = true; $0.hasUnconfirmedMark = true; $0.isReading = true
            $0.isRetryNotDue = true; $0.isAttemptUsed = true; $0.isReadBackPending = true
        }, .skip(.marked))
    }

    func testWaitsKeepTheTableOrder() {
        XCTAssertEqual(decide { $0.hasRegisteredUsername = false; $0.isReady = false }, .wait(.noUsername))
        XCTAssertEqual(decide { $0.isReady = false; $0.isProfileOpen = true }, .wait(.notReady))
        XCTAssertEqual(decide { $0.isProfileOpen = true; $0.isAnotherWriteInFlight = true }, .wait(.profileOpen))
        XCTAssertEqual(decide { $0.isAnotherWriteInFlight = true; $0.hasUnconfirmedMark = true }, .wait(.anotherWrite))
        XCTAssertEqual(decide { $0.hasUnconfirmedMark = true; $0.isReading = true }, .wait(.unconfirmedMark))
        XCTAssertEqual(decide { $0.isReading = true; $0.isRetryNotDue = true }, .wait(.reading))
    }

    func testWaitsComeBeforeTheReadBack() {
        XCTAssertEqual(decide {
            $0.isRetryNotDue = true; $0.isAttemptUsed = true; $0.isReadBackPending = true
        }, .wait(.retryNotDue))
        XCTAssertEqual(decide { $0.isProfileOpen = true; $0.isAttemptUsed = true; $0.isReadBackPending = true },
                       .wait(.profileOpen))
    }

    func testUsedAttemptWithANotReadyIdentityWaitsRatherThanSkips() {
        XCTAssertEqual(decide { $0.isReady = false; $0.isAttemptUsed = true }, .wait(.notReady))
    }

    // MARK: - Testnet predicate

    func testTestnetPredicateMatchesOnlyTheTestnetKey() {
        XCTAssertTrue(ProfileShieldedAutoPublishDecision.isTestnet(scope(.testnet)))
        XCTAssertFalse(ProfileShieldedAutoPublishDecision.isTestnet(scope(.mainnet)))
        XCTAssertFalse(ProfileShieldedAutoPublishDecision.isTestnet(scope(.devnet)))
    }

    func testTheAdmissionStopsOnTheDevicesMarkTheHoldersMarkAndAWriteOfTheScope() {
        typealias Admission = ProfileShieldedAutomaticAdmission
        XCTAssertNil(Admission.stop(isMarked: false, storeState: .idle))
        XCTAssertEqual(Admission.stop(isMarked: false, storeState: .writing(.automatic)), .writing)
        XCTAssertEqual(Admission.stop(isMarked: false, storeState: .writing(.holder(.publish))), .writing)
        XCTAssertEqual(Admission.stop(isMarked: false, storeState: .unconfirmed(target: .own)), .unconfirmedMark)
        for state: ProfileShieldedAddressScopeState in [.idle, .writing(.automatic), .unconfirmed(target: .own)] {
            XCTAssertEqual(Admission.stop(isMarked: true, storeState: state), .marked, "\(state)")
        }
    }
}
