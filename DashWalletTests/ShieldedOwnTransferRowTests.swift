@testable import dashpay
import XCTest

/// The presentation of an own-transfer History row and its details sheet: the pure mapping from
/// `ShieldedPairedRowKind.ownTransfer` to the texts and amounts the view draws (screens.md SCR-02, SCR-09).
final class ShieldedOwnTransferRowTests: XCTestCase {
    private let shielded: UInt32 = 0
    private let identity: UInt32 = 0x4000_0000

    private typealias Presentation = ShieldedOwnTransferPresentation

    private var internalTransfer: String { String(localized: "Internal Transfer") }
    private var shieldedName: String { String(localized: "Shielded") }
    private var identityName: String { String(localized: "Identity Shielded") }
    private var confirming: String { String(localized: "Confirming") }

    private func own(
        from: UInt32, to: UInt32, amount: UInt64 = 10_000_000, fee: ShieldedOwnTransferFee = .known(1_141_400),
        pending: Bool = false
    ) -> Presentation? {
        Presentation(kind: .ownTransfer(from: from, to: to, amount: amount, fee: fee, pending: pending))
    }

    private func value(_ lines: [Presentation.DetailLine], _ label: String) -> Presentation.DetailValue? {
        lines.first { $0.label == label }?.value
    }

    // MARK: Row (SCR-02)

    func testRowTitleIsInternalTransfer() throws {
        let row = try XCTUnwrap(own(from: shielded, to: identity))
        XCTAssertEqual(row.title, internalTransfer)
    }

    func testSubtitleNamesShieldedToIdentityShielded() throws {
        let row = try XCTUnwrap(own(from: shielded, to: identity))
        XCTAssertEqual(row.detailsText, String(localized: "Shielded → Identity Shielded"))
        XCTAssertEqual(row.detailsText, "Shielded → Identity Shielded")
    }

    func testSubtitleOfReverseDirection() throws {
        let row = try XCTUnwrap(own(from: identity, to: shielded))
        XCTAssertEqual(row.detailsText, String(localized: "Identity Shielded → Shielded"))
        XCTAssertEqual(row.detailsText, "Identity Shielded → Shielded")
    }

    func testAmountIsCreditsConvertedToDuffsWithTwoWayArrowsAndNoSign() throws {
        // 1 duff = 1000 credits; the amount is the one credited to the target.
        let row = try XCTUnwrap(own(from: shielded, to: identity, amount: 10_000_000))
        XCTAssertEqual(row.amountDuffs, 10_000)
        XCTAssertFalse(row.showsDirectionSign)
        XCTAssertEqual(row.amountAccessorySystemImage, "arrow.triangle.2.circlepath")
    }

    func testPendingRowShowsConfirmingAndSettledRowShowsNone() throws {
        let pending = try XCTUnwrap(own(from: shielded, to: identity, pending: true))
        XCTAssertEqual(pending.trailingStatusText, confirming)
        XCTAssertEqual(pending.trailingStatusText, "Confirming")
        let settled = try XCTUnwrap(own(from: shielded, to: identity, pending: false))
        XCTAssertNil(settled.trailingStatusText)
    }

    // MARK: Details (SCR-09)

    func testDetailsLinesTypeFromToFee() throws {
        let row = try XCTUnwrap(own(from: shielded, to: identity, fee: .known(1_141_400)))
        XCTAssertEqual(row.detailLines.map(\.label), [
            String(localized: "Type"), String(localized: "From"), String(localized: "To"),
            String(localized: "Transfer fee"),
        ])
        XCTAssertEqual(value(row.detailLines, String(localized: "Type")), .text(internalTransfer))
        XCTAssertEqual(value(row.detailLines, String(localized: "From")), .text(shieldedName))
        XCTAssertEqual(value(row.detailLines, String(localized: "To")), .text(identityName))
        // The review's fee: 11_141_400 credits debited round up to 11_142, the 10_000 moved down (SCR-09).
        XCTAssertEqual(value(row.detailLines, String(localized: "Transfer fee")), .dashAmount(duffs: 1_142))
    }

    func testDetailsFromAndToSwapInReverseDirection() throws {
        let row = try XCTUnwrap(own(from: identity, to: shielded))
        XCTAssertEqual(value(row.detailLines, String(localized: "From")), .text(identityName))
        XCTAssertEqual(value(row.detailLines, String(localized: "To")), .text(shieldedName))
    }

    func testFeeNotKnownIsTextNotZero() throws {
        let row = try XCTUnwrap(own(from: shielded, to: identity, fee: .notKnown))
        let fee = value(row.detailLines, String(localized: "Transfer fee"))
        XCTAssertEqual(fee, .text(String(localized: "Not known")))
        XCTAssertEqual(fee, .text("Not known"))
        XCTAssertNotEqual(fee, .dashAmount(duffs: 0))
    }

    func testPendingAddsStatusConfirmingLine() throws {
        let pending = try XCTUnwrap(own(from: shielded, to: identity, pending: true))
        XCTAssertEqual(value(pending.detailLines, String(localized: "Status")), .text(confirming))
        let settled = try XCTUnwrap(own(from: shielded, to: identity, pending: false))
        XCTAssertNotEqual(value(settled.detailLines, String(localized: "Status")), .text(confirming))
    }

    // MARK: Other kinds

    func testOtherRowKindsHaveNoOwnTransferPresentation() {
        let kinds: [ShieldedPairedRowKind] = [.sent, .received, .other(.shield)]
        for kind in kinds {
            switch kind {
            case .ownTransfer:
                XCTFail("not an other kind")
            case .sent, .received, .other:
                XCTAssertNil(Presentation(kind: kind))
            }
        }
    }
}
