@testable import dashpay
import SwiftDashSDK
import XCTest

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

    private func reading(_ address: ShieldedAddressReading.Address, profile: Bool = true,
                         otherFields: Bool = true) -> ProfileShieldedAddressReadResult {
        .reading(ShieldedAddressReading(address: address, profileExists: profile, hasOtherFields: otherFields))
    }

    private func make(store: ProfileShieldedAddressScopeState = .idle, read: ProfileShieldedAddressReadResult?,
                      confirmation: ProfileShieldedAddressConfirmation? = nil,
                      outcome: ProfileShieldedAddressOutcome? = nil) -> ProfileShieldedAddressDisplayState {
        ProfileShieldedAddressDisplay.make(store: store, read: read, confirmation: confirmation, outcome: outcome,
                                           network: .testnet)
    }

    // MARK: - One row per SCR-02 state

    func testCheckingOffersNoAction() {
        let state = make(read: nil)
        XCTAssertEqual(state.kind, .checking)
        XCTAssertEqual(state.status, Texts.checking)
        XCTAssertTrue(state.showsProgress)
        XCTAssertEqual(state.actions, [])
    }

    func testAnEditProfileSaveSaysUpdatingAndOffersNoAction() {
        let state = ProfileShieldedAddressDisplay.make(store: .idle, read: nil, confirmation: nil, outcome: nil,
                                                       network: .testnet, savingProfile: true)
        XCTAssertEqual(state.kind, .updatingProfile)
        XCTAssertEqual(state.status, Texts.updatingProfile)
        XCTAssertEqual(state.status, "Updating the profile…")
        XCTAssertTrue(state.showsProgress)
        XCTAssertEqual(state.actions, [])
    }

    /// AC-13: writing, unconfirmed, then the Edit Profile save, then not ready and the rest.
    func testAnEditProfileSaveRanksBelowTheMarkAndAboveEveryRead() {
        func make(_ store: ProfileShieldedAddressScopeState,
                  _ read: ProfileShieldedAddressReadResult?) -> ProfileShieldedAddressDisplayState.Kind {
            ProfileShieldedAddressDisplay.make(store: store, read: read, confirmation: nil, outcome: nil,
                                               network: .testnet, savingProfile: true).kind
        }
        XCTAssertEqual(make(.writing(.holder(.publish)), nil), .writing)
        XCTAssertEqual(make(.unconfirmed(target: .own), nil), .unconfirmed)
        for read: ProfileShieldedAddressReadResult? in [nil, .notReady, .unsupported, .notKnown, reading(.own)] {
            XCTAssertEqual(make(.idle, read), .updatingProfile)
            XCTAssertEqual(make(.writing(.automatic), read), .updatingProfile,
                           "an automatic write being waited for was not shown as «Updating the profile…»")
        }
    }

    /// AC-10: past the opening's wait, an automatic write still in flight shows what the read finds, never the
    /// holder's «Writing the change» or «not confirmed yet».
    func testAnAutomaticWriteNotWaitedForShowsTheRead() {
        func make(_ read: ProfileShieldedAddressReadResult?) -> ProfileShieldedAddressDisplayState {
            ProfileShieldedAddressDisplay.make(store: .writing(.automatic), read: read, confirmation: nil,
                                               outcome: nil, network: .testnet)
        }
        XCTAssertEqual(make(nil).kind, .checking)
        XCTAssertEqual(make(.notKnown).kind, .notKnown)
        XCTAssertEqual(make(.notKnown).actions, [.checkAgain])
        XCTAssertEqual(make(reading(.none)).kind, .notPublished)
        XCTAssertEqual(make(reading(.own)).kind, .published)
    }

    func testNotKnownOffersCheckAgainOnly() {
        let state = make(read: .notKnown)
        XCTAssertEqual(state.kind, .notKnown)
        XCTAssertEqual(state.status, "Not known yet")
        XCTAssertEqual(state.actions, [.checkAgain])
    }

    func testNotReadyOffersNoActionEvenWithAnAddressOnTheProfile() {
        let state = make(read: .notReady)
        XCTAssertEqual(state.kind, .notReady)
        XCTAssertEqual(state.status, "Identity Shielded is not ready yet")
        XCTAssertEqual(state.actions, [])
    }

    func testNotAvailableOffersNoAction() {
        let state = make(read: .unsupported)
        XCTAssertEqual(state.kind, .notAvailable)
        XCTAssertEqual(state.status, "Not available on this network yet")
        XCTAssertEqual(state.actions, [])
    }

    func testNotPublishedShowsTheFourLineNoticeAndPublish() {
        let state = make(read: reading(.none))
        XCTAssertEqual(state.kind, .notPublished)
        XCTAssertEqual(state.status, "Not published")
        XCTAssertEqual(state.detailLines, Texts.notice)
        XCTAssertEqual(state.detailLines.count, 4)
        XCTAssertEqual(state.actions, [.publish])
        XCTAssertNil(state.shortForm)
    }

    func testNoProfileOrNoOtherFieldAddsTheDisplayNameLine() {
        for read in [reading(.none, profile: false, otherFields: false),
                     reading(.none, profile: true, otherFields: false)] {
            let state = make(read: read)
            XCTAssertEqual(state.detailLines, Texts.notice + [Texts.nothingElseOnProfile])
            XCTAssertEqual(state.actions, [.publish])
        }
    }

    func testPublishedOffersRemoveAndNeverShowsTheOwnAddress() {
        let state = make(read: reading(.own))
        XCTAssertEqual(state.kind, .published)
        XCTAssertEqual(state.status, "Published")
        XCTAssertEqual(state.actions, [.remove])
        XCTAssertNil(state.shortForm)
        XCTAssertEqual(state.detailLines, [])
    }

    func testConfirmRemoveOfTheOwnAddressIsInPlaceWithRemoveAndCancel() {
        let state = make(read: reading(.own), confirmation: .remove)
        XCTAssertEqual(state.status, "Published")
        XCTAssertEqual(state.detailLines, Texts.confirmRemoveOwn)
        XCTAssertEqual(state.actions, [.confirmRemove, .cancel])
    }

    func testPublishedOffersAUsableRemove() {
        let state = make(read: reading(.own))
        XCTAssertEqual(state.disabledActions, [])
        XCTAssertTrue(state.isUsable(.remove))
    }

    func testPublishedAsTheOnlyFieldShowsRemoveNotUsableAndTheReasonWithoutATap() {
        for confirmation: ProfileShieldedAddressConfirmation? in [nil, .remove, .replace] {
            let state = make(read: reading(.own, otherFields: false), confirmation: confirmation)
            XCTAssertEqual(state.kind, .published)
            XCTAssertEqual(state.status, "Published")
            XCTAssertEqual(state.detailLines, [Texts.onlyField], "\(String(describing: confirmation))")
            XCTAssertEqual(state.actions, [.remove])
            XCTAssertEqual(state.disabledActions, [.remove])
            XCTAssertFalse(state.isUsable(.remove))
        }
    }

    func testTheOnlyFieldOutcomeIsNotShownTwiceUnderTheOnlyFieldReason() {
        let state = make(read: reading(.own, otherFields: false), outcome: .notSent(.onlyField))
        XCTAssertEqual(state.detailLines, [Texts.onlyField])
        XCTAssertNil(state.outcomeLine)
        let other = make(read: reading(.own, otherFields: false), outcome: .refused)
        XCTAssertEqual(other.outcomeLine, Texts.refused)
    }

    func testAnotherAddressShowsTheShortFormTheExplanationReplaceAndRemoveNeverPublish() throws {
        let state = make(read: reading(.other(Self.otherBytes)))
        XCTAssertEqual(state.kind, .another)
        XCTAssertEqual(state.status, "Another address is published")
        let text = try XCTUnwrap(DashPayProfile.paymentAddressString(kind: .shielded, bytes: Self.otherBytes,
                                                                     network: .testnet))
        XCTAssertEqual(state.shortForm, ProfileShieldedAddress.shortForm(text))
        XCTAssertNotNil(state.shortForm)
        XCTAssertEqual(state.detailLines, [Texts.anotherExplanation])
        XCTAssertEqual(state.actions, [.replace, .remove])
    }

    func testConfirmReplaceHoldsTheNoticeAndTheReplaceLines() {
        let state = make(read: reading(.other(Self.otherBytes)), confirmation: .replace)
        XCTAssertEqual(state.status, "Another address is published")
        XCTAssertNotNil(state.shortForm)
        XCTAssertEqual(state.detailLines, Texts.notice + Texts.confirmReplace)
        XCTAssertEqual(state.actions, [.confirmReplace, .cancel])
    }

    func testConfirmRemoveOfAnotherAddressHasTheNeutralWording() {
        let state = make(read: reading(.other(Self.otherBytes)), confirmation: .remove)
        XCTAssertEqual(state.detailLines, Texts.confirmRemoveAnother)
        XCTAssertEqual(state.actions, [.confirmRemove, .cancel])
    }

    func testAnotherAddressAsTheOnlyFieldKeepsReplaceUsableAndShowsRemoveNotUsableWithTheReason() {
        for confirmation: ProfileShieldedAddressConfirmation? in [nil, .remove] {
            let state = make(read: reading(.other(Self.otherBytes), otherFields: false), confirmation: confirmation)
            XCTAssertEqual(state.kind, .another)
            XCTAssertEqual(state.detailLines, [Texts.anotherExplanation, Texts.onlyField])
            XCTAssertEqual(state.actions, [.replace, .remove])
            XCTAssertEqual(state.disabledActions, [.remove])
            XCTAssertTrue(state.isUsable(.replace))
        }
    }

    func testReplaceOnAnotherAddressAsTheOnlyFieldStillConfirms() {
        let state = make(read: reading(.other(Self.otherBytes), otherFields: false), confirmation: .replace)
        XCTAssertEqual(state.actions, [.confirmReplace, .cancel])
        XCTAssertEqual(state.disabledActions, [])
    }

    func testAnotherAddressWithoutAShortFormIsNotKnownNeverAMadeUpString() {
        let state = make(read: reading(.other(Data(repeating: 7, count: 42))))
        XCTAssertEqual(state.kind, .notKnown)
        XCTAssertEqual(state.actions, [.checkAgain])
    }

    func testWritingOffersNoAction() {
        let state = make(store: .writing(.holder(.publish)), read: reading(.none))
        XCTAssertEqual(state.kind, .writing)
        XCTAssertEqual(state.status, "Writing the change to the profile…")
        XCTAssertTrue(state.showsProgress)
        XCTAssertEqual(state.actions, [])
    }

    func testUnconfirmedOffersCheckAgainOnlyAndClaimsNeitherSentNorNotSent() {
        let state = make(store: .unconfirmed(target: .own), read: reading(.none))
        XCTAssertEqual(state.kind, .unconfirmed)
        XCTAssertEqual(state.status, "Not confirmed yet")
        XCTAssertEqual(state.detailLines, ["The change may have been applied. Check again before repeating it."])
        XCTAssertEqual(state.actions, [.checkAgain])
    }

    // MARK: - Outcome lines

    func testEachOutcomeLeavesItsLineUnderTheStateReadAfterIt() {
        let lines: [(ProfileShieldedAddressOutcome, String?)] = [
            (.confirmed, nil),
            (.cancelled, nil),
            (.refusedCredits,
             "Your identity's credits don't cover this change. Add credits with Top Up on this screen."),
            (.refused, "Dash Platform refused the change. Your profile was not changed."),
            (.notSent(.scopeChanged), "The wallet, the identity or the profile changed meanwhile. Nothing was sent."),
            (.notSent(.stateChanged), "The wallet, the identity or the profile changed meanwhile. Nothing was sent."),
            (.notSent(.couldNotCheck), "The profile could not be checked. Nothing was sent."),
            (.notSent(.onlyField), "A profile can't be left empty. Add a display name in Edit Profile first."),
            (.notSent(.anotherWriteInFlight), "Another profile change is being written. Nothing was sent."),
        ]
        for (outcome, line) in lines {
            let state = make(read: reading(.none), outcome: outcome)
            XCTAssertEqual(state.outcomeLine, line, "\(outcome)")
            XCTAssertEqual(state.kind, .notPublished)
            XCTAssertEqual(state.actions, [.publish], "the credits line adds no button")
        }
        XCTAssertEqual(make(read: .notKnown, outcome: .notSent(.couldNotCheck)).actions, [.checkAgain])
    }

    // MARK: - Precedence (AC-13)

    func testWritingWinsOverEverything() {
        let reads: [ProfileShieldedAddressReadResult?] = [nil, .notKnown, .notReady, .unsupported, reading(.own),
                                                          reading(.other(Self.otherBytes))]
        for read in reads {
            XCTAssertEqual(make(store: .writing(.holder(.publish)), read: read, confirmation: .remove).kind, .writing)
        }
    }

    func testUnconfirmedWinsOverNotReadyAndEverythingBelow() {
        let reads: [ProfileShieldedAddressReadResult?] = [nil, .notKnown, .notReady, .unsupported, reading(.own)]
        for read in reads {
            XCTAssertEqual(make(store: .unconfirmed(target: .own), read: read).kind, .unconfirmed)
        }
    }

    func testNotReadyWinsOverUnsupportedAndProfileStates() {
        XCTAssertEqual(make(read: .notReady, confirmation: .remove).kind, .notReady)
        XCTAssertEqual(make(read: .notReady).actions, [])
    }

    func testUnsupportedWinsOverCheckingAndNotKnown() {
        XCTAssertEqual(make(read: .unsupported, outcome: .notSent(.couldNotCheck)).kind, .notAvailable)
        XCTAssertEqual(make(read: .unsupported).actions, [])
    }

    func testAConfirmationIsIgnoredOutsidePublishedAndAnother() {
        XCTAssertEqual(make(read: reading(.none), confirmation: .remove).actions, [.publish])
        XCTAssertEqual(make(read: .notKnown, confirmation: .replace).actions, [.checkAgain])
    }

    // MARK: - While a change starts: the PIN and the fresh read (OD-51)

    func testWhileAChangeStartsTheStateStaysWithASpinnerAndNoAction() {
        let reads: [ProfileShieldedAddressReadResult] = [reading(.none), reading(.own),
                                                         reading(.other(Self.otherBytes))]
        for read in reads {
            let shown = make(read: read)
            let starting = ProfileShieldedAddressDisplay.make(store: .idle, read: read, confirmation: nil,
                                                              outcome: .refused, network: .testnet, starting: true)
            XCTAssertEqual(starting.kind, shown.kind)
            XCTAssertEqual(starting.status, shown.status)
            XCTAssertEqual(starting.detailLines, shown.detailLines)
            XCTAssertEqual(starting.shortForm, shown.shortForm)
            XCTAssertTrue(starting.showsProgress)
            XCTAssertEqual(starting.actions, [])
            XCTAssertNil(starting.outcomeLine)
        }
    }

    func testWritingStillWinsOverAStartingChange() {
        let state = ProfileShieldedAddressDisplay.make(store: .writing(.holder(.publish)), read: reading(.none),
                                                       confirmation: nil, outcome: nil, network: .testnet,
                                                       starting: true)
        XCTAssertEqual(state.kind, .writing)
    }

    func testAChangeTheWalletNeverSentSaysNothingWasSent() {
        XCTAssertEqual(ProfileShieldedAddressDisplay.outcomeLine(.notSent(.notDelivered)),
                       "The wallet could not send the change. Nothing was sent.")
    }


    func testAnotherAddressOfTheIdentitysOwnAccountDoesNotSayItsPaymentsMissTheIdentity() {
        let read = ProfileShieldedAddressReadResult.reading(
            ShieldedAddressReading(address: .other(Self.otherBytes), profileExists: true, hasOtherFields: true,
                                   isOwnAccountAddress: true))
        let state = make(read: read)
        XCTAssertEqual(state.kind, .another)
        XCTAssertEqual(state.actions, [.replace, .remove])
        XCTAssertEqual(state.detailLines, [Texts.ownAccountExplanation])
        XCTAssertFalse(state.detailLines.contains(Texts.anotherExplanation))
    }

}
