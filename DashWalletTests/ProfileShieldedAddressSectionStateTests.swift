@testable import dashpay
import SwiftDashSDK
import XCTest

/// The section's read-only status line: one row per state, and no state offers anything but Check again while the
/// state is not known (MO-1236 AC-2).
final class ProfileShieldedAddressSectionStateTests: XCTestCase {
    private typealias Texts = ProfileShieldedAddressDisplay.Texts

    /// 43 bytes the SDK reads as a shielded address of testnet (searched, so valid by the SDK's own rule).
    private static let otherBytes: Data = {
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

    private func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true) -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: profile))
    }

    private func make(_ read: ProfileShieldedAddressReadResult?,
                      savingProfile: Bool = false) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplay.make(read: read, network: .testnet, savingProfile: savingProfile)
    }

    // MARK: - One row per state

    func testCheckingShowsASpinnerAndOffersNothing() {
        let state = make(nil)
        XCTAssertEqual(state.kind, .checking)
        XCTAssertEqual(state.status, Texts.checking)
        XCTAssertTrue(state.showsProgress)
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testAProfileWriteWaitedForSaysUpdatingAndOffersNothing() {
        let state = make(reading(.own), savingProfile: true)
        XCTAssertEqual(state.kind, .updatingProfile)
        XCTAssertEqual(state.status, "Updating the profile…")
        XCTAssertTrue(state.showsProgress)
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testNotKnownOffersCheckAgainOnly() {
        let state = make(.notKnown)
        XCTAssertEqual(state.kind, .notKnown)
        XCTAssertEqual(state.status, "Not known yet")
        XCTAssertTrue(state.offersCheckAgain)
        XCTAssertFalse(state.showsProgress)
    }

    func testNotReadyOffersNothing() {
        let state = make(.notReady)
        XCTAssertEqual(state.kind, .notReady)
        XCTAssertEqual(state.status, Texts.notReady)
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testNotAvailableOffersNothing() {
        let state = make(.unsupported)
        XCTAssertEqual(state.kind, .notAvailable)
        XCTAssertEqual(state.status, Texts.notAvailable)
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testNotPublishedSaysNotPublishedYetWithNoNoticeAndNoPublish() {
        for read in [reading(.none), reading(.none, profile: false)] {
            let state = make(read)
            XCTAssertEqual(state.kind, .notPublished)
            XCTAssertEqual(state.status, "Not published yet")
            XCTAssertEqual(state.detailLines, [])
            XCTAssertFalse(state.offersCheckAgain)
        }
    }

    func testNotPublishedWhenTheAppWillNotAddItByItselfSaysNotPublished() {
        let state = ProfileShieldedAddressDisplay.make(read: reading(.none), network: .testnet, publishesByItself: false)
        XCTAssertEqual(state.kind, .notPublished)
        XCTAssertEqual(state.status, "Not published")
        XCTAssertFalse(state.offersCheckAgain)
        // Only a profile with no address reads it: the other states are what they are.
        let published = ProfileShieldedAddressDisplay.make(read: reading(.own), network: .testnet,
                                                           publishesByItself: false)
        XCTAssertEqual(published.status, "Published")
    }

    func testPublishedNeverShowsTheOwnAddressAndOffersNothing() {
        let state = make(reading(.own))
        XCTAssertEqual(state.kind, .published)
        XCTAssertEqual(state.status, "Published")
        XCTAssertNil(state.shortForm)
        XCTAssertEqual(state.detailLines, [])
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testAnotherAddressShowsTheShortFormAndTheExplanationOnly() throws {
        let state = make(reading(.other(Self.otherBytes)))
        XCTAssertEqual(state.kind, .another)
        XCTAssertEqual(state.status, "Another address is published")
        let text = try XCTUnwrap(DashPayProfile.paymentAddressString(kind: .shielded, bytes: Self.otherBytes,
                                                                     network: .testnet))
        XCTAssertEqual(state.shortForm, ProfileShieldedAddress.shortForm(text))
        XCTAssertNotNil(state.shortForm)
        XCTAssertEqual(state.detailLines, [Texts.anotherExplanation])
        XCTAssertFalse(state.offersCheckAgain)
    }

    func testAnotherAddressOfTheIdentitysOwnAccountDoesNotSayItsPaymentsMissTheIdentity() {
        let read = ProfileShieldedAddressReadResult.reading(
            ShieldedAddressReading(address: .other(Self.otherBytes), profileExists: true,
                                   isOwnAccountAddress: true))
        let state = make(read)
        XCTAssertEqual(state.kind, .another)
        XCTAssertEqual(state.detailLines, [Texts.ownAccountExplanation])
        XCTAssertFalse(Texts.ownAccountExplanation.contains("Replace"), "the explanation names a removed control")
    }

    func testAnotherAddressWithoutAShortFormIsNotKnownNeverAMadeUpString() {
        let state = make(reading(.other(Data(repeating: 7, count: 42))))
        XCTAssertEqual(state.kind, .notKnown)
        XCTAssertTrue(state.offersCheckAgain)
    }

    // MARK: - Precedence

    func testAProfileWriteWaitedForWinsOverEveryRead() {
        let reads: [ProfileShieldedAddressReadResult?] = [nil, .notKnown, .notReady, .unsupported, reading(.own),
                                                          reading(.none), reading(.other(Self.otherBytes))]
        for read in reads {
            XCTAssertEqual(make(read, savingProfile: true).kind, .updatingProfile, "\(String(describing: read))")
        }
    }

    // MARK: - No control changes the address

    func testOnlyNotKnownOffersAnActionInEveryState() {
        let reads: [ProfileShieldedAddressReadResult?] = [nil, .notKnown, .notReady, .unsupported, reading(.own),
                                                          reading(.none),
                                                          reading(.none, profile: false),
                                                          reading(.other(Self.otherBytes))]
        for read in reads {
            for saving in [false, true] {
                let state = make(read, savingProfile: saving)
                XCTAssertEqual(state.offersCheckAgain, state.kind == .notKnown, "\(String(describing: read))")
            }
        }
    }

    func testNoTextOfTheSectionNamesPublishRemoveOrReplace() {
        let texts = [Texts.title, Texts.checking, Texts.notKnown, Texts.updatingProfile, Texts.notReady,
                     Texts.notAvailable, Texts.notPublished, Texts.notPublishedByItself, Texts.published, Texts.another,
                     Texts.anotherExplanation, Texts.ownAccountExplanation, Texts.checkAgain]
        for text in texts {
            // The control names as whole words: «Published» is a state, not the Publish button.
            for verb in ["Publish", "Remove", "Replace", "Top Up"] {
                XCTAssertNil(text.range(of: "\\b\(verb)\\b", options: .regularExpression), "«\(text)» names \(verb)")
            }
        }
    }
}
