import SwiftDashSDK
import XCTest
@testable import dashpay

final class IdentityShieldedCardModelTests: XCTestCase {
    func testThereIsNoCardWithoutAnIdentity() {
        XCTAssertNil(model(.noIdentity))
        XCTAssertNil(model(.unresolved, hasIdentity: false), "not known whether there is an identity")
    }

    func testAnUnknownBalanceIsNeverShownAsZero() {
        XCTAssertEqual(model(.unresolved)?.balance, .syncing)
        XCTAssertEqual(model(.syncing)?.balance, .syncing)
        XCTAssertEqual(model(.unknown)?.balance, .notKnown)
        XCTAssertEqual(model(.available(credits: 0))?.balance, .known(duffs: 0))
        XCTAssertEqual(model(.available(credits: 10_000_000_999))?.balance, .known(duffs: 10_000_000))
    }

    func testHeldCreditsAreANoteBesideTheBalance() {
        let held = model(.available(credits: 5_000), held: 7_000)
        XCTAssertEqual(held?.balance, .known(duffs: 5))
        XCTAssertEqual(held?.heldNote, ShieldedHeldAmount.text(heldCredits: 7_000))
        XCTAssertNotNil(held?.heldNote)
        XCTAssertNil(model(.available(credits: 5_000))?.heldNote)
    }

    func testHiddenBalancesShowNoAmountAndKeepAStatus() {
        let hidden = model(.available(credits: 5_000), held: 7_000, isHidden: true)
        XCTAssertEqual(hidden?.balance, .hidden)
        XCTAssertNil(hidden?.heldNote)
        XCTAssertEqual(model(.syncing, isHidden: true)?.balance, .syncing)
        XCTAssertEqual(model(.unknown, isHidden: true)?.balance, .notKnown)
    }

    func testAMoveIsOfferedForWhatTheAccountCanSend() {
        let balance = IdentityShieldedState.available(credits: 9_000_000)
        XCTAssertEqual(model(balance, received: .stub(movableCredits: 1))?.move, .offered)
        XCTAssertEqual(
            model(balance, received: .stub(loneTransferFee: 20_000_001))?.move, .belowFee(duffs: 20_001),
            "never less than what is paid")
    }

    func testNothingIsCalledTooSmallBeforeTheAccountWasRead() {
        let balance = IdentityShieldedState.available(credits: 9_000_000)
        XCTAssertEqual(model(balance, received: .stub(isEstablished: false))?.move, .syncing)
        XCTAssertEqual(model(balance, received: .stub(isAccountProved: false))?.move, .syncing)
        XCTAssertEqual(model(balance, received: nil)?.move, IdentityShieldedCardModel.Move.none)
    }

    func testNoMoveIsOfferedForNothingOrWhileAPaymentHoldsAPart() {
        let received = ReceivedShieldedPayments.stub(movableCredits: 1)
        for state in [IdentityShieldedState.unresolved, .syncing, .unknown, .available(credits: 0)] {
            XCTAssertEqual(model(state, received: received)?.move, IdentityShieldedCardModel.Move.none, "\(state)")
        }
        XCTAssertEqual(
            model(.available(credits: 9), held: 7, received: received)?.move, IdentityShieldedCardModel.Move.none)
    }

    private func model(
        _ state: IdentityShieldedState, hasIdentity: Bool = true, held: UInt64 = 0,
        received: ReceivedShieldedPayments? = nil, isHidden: Bool = false
    ) -> IdentityShieldedCardModel? {
        IdentityShieldedCardModel(
            hasIdentity: hasIdentity, state: state, heldCredits: held, received: received, isBalanceHidden: isHidden)
    }
}
