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

    private func model(
        _ state: IdentityShieldedState, hasIdentity: Bool = true, held: UInt64 = 0, isHidden: Bool = false
    ) -> IdentityShieldedCardModel? {
        IdentityShieldedCardModel(hasIdentity: hasIdentity, state: state, heldCredits: held, isBalanceHidden: isHidden)
    }
}
