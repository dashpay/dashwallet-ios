//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import DashUIKit
import XCTest
@testable import dashpay

/// The Create Username cost row while Shielded is the chosen source: what
/// stops it, in the words and mark the form shows.
@MainActor
final class CreateUsernameShieldedCostTests: XCTestCase {
    private typealias Blocker = CreateUsernameViewModel.ShieldedCostBlocker

    func testStandardNameUsesSmallestDenomination() {
        XCTAssertEqual(ShieldedIdentityFundingReadiness.requiredCredits(forContestedName: false), 3_000_000_000)
        XCTAssertEqual(ShieldedIdentityFundingReadiness.requiredCredits(forContestedName: true), 25_000_000_000)
    }

    func testReadyStateBlocksNothing() {
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(for: .ready))
    }

    func testRestingFundsReportWhenTheyAreReady() {
        let readyAt = Date(timeIntervalSinceNow: 600)
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(for: .maturing(readyAt: readyAt)),
            .resting(readyAt: readyAt))
    }

    /// Readiness counts in credits; the form states duffs, rounded up so the
    /// stated amount is never short of what is missing.
    func testShortfallIsStatedInDuffsRoundedUp() {
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(
                for: .needsFunding(shortfallCredits: 5_000_000_001)),
            .short(shortfallDuffs: 5_000_001))
    }

    func testPoolBelowMinimumIsItsOwnBlocker() {
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(for: .poolTooSmall(current: 120)),
            .poolTooSmall(current: 120))
    }

    /// The exit's readiness counts for a new identity only. An identity the
    /// registration reuses is judged by its top-up: covered, or how much is
    /// missing in Shielded.
    func testReadinessBlocksOnlyANewIdentity() {
        let maturing = ShieldedIdentityFundingReadiness.State.maturing(readyAt: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(
                source: .shielded, identityTopUpDuffs: nil, topUpCapacity: .withoutFee(duffs: 0), readiness: maturing),
            .resting(readyAt: Date(timeIntervalSince1970: 0)))
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(
            source: .core, identityTopUpDuffs: nil, topUpCapacity: .withoutFee(duffs: 0), readiness: maturing))
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(
            source: .shielded, identityTopUpDuffs: 0, topUpCapacity: .withoutFee(duffs: 0), readiness: maturing))
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(
            source: .shielded, identityTopUpDuffs: 50_000, topUpCapacity: .withoutFee(duffs: 50_000), readiness: maturing))
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(
                source: .shielded, identityTopUpDuffs: 50_000, topUpCapacity: .withoutFee(duffs: 20_000), readiness: maturing),
            .short(shortfallDuffs: 30_000))
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(
            source: .shielded, identityTopUpDuffs: nil, topUpCapacity: .withoutFee(duffs: 0), readiness: nil))
    }

    func testRestingTodayNamesTheTimeWithoutAnError() {
        let now = Self.date(hour: 15, minute: 30)
        let readyAt = now.addingTimeInterval(10 * 60)
        let (text, state) = Blocker.resting(readyAt: readyAt).criterion(now: now, calendar: Self.calendar)
        XCTAssertEqual(text, "Your recently shielded Dash can be used for this username at \(Self.time(readyAt))")
        XCTAssertEqual(state, .pending)
    }

    func testRestingPastMidnightSaysTomorrow() {
        let now = Self.date(hour: 23, minute: 0)
        let readyAt = now.addingTimeInterval(3 * 60 * 60)
        let (text, state) = Blocker.resting(readyAt: readyAt).criterion(now: now, calendar: Self.calendar)
        XCTAssertEqual(text, "Your recently shielded Dash can be used for this username tomorrow at \(Self.time(readyAt))")
        XCTAssertEqual(state, .pending)
    }

    /// A clock that has already passed the ready time is not "tomorrow".
    func testRestingInThePastNamesTheTime() {
        let now = Self.date(hour: 0, minute: 5)
        let readyAt = now.addingTimeInterval(-10 * 60)
        let (text, _) = Blocker.resting(readyAt: readyAt).criterion(now: now, calendar: Self.calendar)
        XCTAssertEqual(text, "Your recently shielded Dash can be used for this username at \(Self.time(readyAt))")
    }

    /// The source is chosen once, on the privacy page: a short Shielded
    /// balance asks for the shortfall and never points at the Dash balance,
    /// whatever that balance holds.
    func testShortfallNeverOffersTheDashBalance() {
        let amount = UInt64(5_000_000).dashAmount.formattedDashAmountWithoutCurrencySymbol
        let (text, state) = Blocker.short(shortfallDuffs: 5_000_000).criterion()
        XCTAssertEqual(text, "Add \(amount) Dash to your Shielded balance to create this username")
        XCTAssertFalse(text.contains("Dash balance"))
        XCTAssertEqual(state, .failed)
    }

    func testPoolBelowMinimumWaitsWithoutAnError() {
        let (text, state) = Blocker.poolTooSmall(current: 120).criterion()
        XCTAssertEqual(text, CreateUsernameViewModel.shieldedPoolTooSmallMessage(current: 120))
        XCTAssertTrue(text.contains("120 of the 250 notes"))
        XCTAssertEqual(state, .pending)
    }

    func testShieldedOnlyFundingNamesTheMatureBalance() {
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedOnlyFunding(
                reusesIdentity: false, dashBalanceCovers: false, shieldedReady: true, matureCredits: 3_000_000_000),
            .standardOnly(matureDuffs: 3_000_000))
    }

    /// From the contested denomination Shielded pays for any name, so the
    /// sheet warns about no price, whatever the Dash balance holds.
    func testShieldedOnlyFundingCoversEveryNameFromTheContestedDenomination() {
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedOnlyFunding(
                reusesIdentity: false, dashBalanceCovers: false, shieldedReady: true, matureCredits: 25_000_000_000),
            .everyName)
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedOnlyFunding(
                reusesIdentity: false, dashBalanceCovers: true, shieldedReady: true, matureCredits: 25_000_000_000),
            .everyName)
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedOnlyFunding(
                reusesIdentity: false, dashBalanceCovers: false, shieldedReady: true, matureCredits: 24_999_999_999),
            .standardOnly(matureDuffs: 24_999_999))
    }

    /// The Dash balance keeps its own line; Shielded that cannot pay yet
    /// says nothing here.
    func testShieldedOnlyFundingStepsAsideOtherwise() {
        XCTAssertNil(CreateUsernameViewModel.shieldedOnlyFunding(
            reusesIdentity: false, dashBalanceCovers: true, shieldedReady: true, matureCredits: 3_000_000_000))
        XCTAssertNil(CreateUsernameViewModel.shieldedOnlyFunding(
            reusesIdentity: false, dashBalanceCovers: false, shieldedReady: false, matureCredits: 3_000_000_000))
    }

    /// An existing identity pays only its shortfall, so the sheet does not
    /// say which names the Shielded balance covers.
    func testShieldedOnlyFundingSaysNothingForAnExistingIdentity() {
        XCTAssertNil(CreateUsernameViewModel.shieldedOnlyFunding(
            reusesIdentity: true, dashBalanceCovers: false, shieldedReady: true, matureCredits: 3_000_000_000))
        XCTAssertNil(CreateUsernameViewModel.shieldedOnlyFunding(
            reusesIdentity: true, dashBalanceCovers: false, shieldedReady: true, matureCredits: 25_000_000_000))
    }

    func testTopUpShortfallIsWhatTheCeilingLacks() {
        func shortfall(_ topUp: UInt64?, _ ceiling: UInt64) -> UInt64? {
            CreateUsernameViewModel.shieldedTopUpShortfallDuffs(identityTopUpDuffs: topUp, topUpCapacity: .withoutFee(duffs: ceiling))
        }
        XCTAssertNil(shortfall(nil, 0))
        XCTAssertNil(shortfall(0, 0))
        XCTAssertNil(shortfall(50_000, 50_000))
        XCTAssertEqual(shortfall(50_000, 49_999), 1)
    }

    /// An existing identity passes with Shielded chosen when Shielded covers
    /// its top-up, whatever the exit's readiness; a new identity waits for it.
    func testShieldedPaysForACoveredTopUp() {
        func pays(_ topUp: UInt64?, ready: Bool, ceiling: UInt64) -> Bool {
            CreateUsernameViewModel.shieldedPays(
                identityTopUpDuffs: topUp, shieldedReady: ready, topUpCapacity: .withoutFee(duffs: ceiling))
        }
        XCTAssertTrue(pays(0, ready: false, ceiling: 0))
        XCTAssertFalse(pays(nil, ready: false, ceiling: 50_000))
        XCTAssertTrue(pays(nil, ready: true, ceiling: 0))
        XCTAssertTrue(pays(50_000, ready: false, ceiling: 50_000))
        XCTAssertFalse(pays(50_000, ready: true, ceiling: 49_999))
    }

    /// A cached resting state is evaluated again once its ready time comes.
    func testRestingStateGoesStaleAtItsReadyTime() {
        let now = Self.date(hour: 12, minute: 0)
        XCTAssertTrue(CreateUsernameViewModel.isPastReadyTime(.maturing(readyAt: now), now: now))
        XCTAssertTrue(CreateUsernameViewModel.isPastReadyTime(.maturing(readyAt: now.addingTimeInterval(-60)), now: now))
        XCTAssertFalse(CreateUsernameViewModel.isPastReadyTime(.maturing(readyAt: now.addingTimeInterval(60)), now: now))
        XCTAssertFalse(CreateUsernameViewModel.isPastReadyTime(.ready, now: now))
    }

    func testJoinNoteNamesTheMinimumWhenNothingPays() {
        XCTAssertEqual(
            CreateUsernameViewModel.joinBalanceNote(
                canProceed: false, transparentCoversEveryName: false, shieldedOnlyFunding: nil),
            .minimum)
    }

    /// A balance that covers every name leaves nothing to warn about, even
    /// with a standard name's worth in Shielded.
    func testJoinNoteIsSilentWhenTheDashBalanceCoversEveryName() {
        XCTAssertNil(CreateUsernameViewModel.joinBalanceNote(
            canProceed: true, transparentCoversEveryName: true, shieldedOnlyFunding: .standardOnly(matureDuffs: 3_000_000)))
        XCTAssertNil(CreateUsernameViewModel.joinBalanceNote(
            canProceed: true, transparentCoversEveryName: false, shieldedOnlyFunding: .everyName))
    }

    func testJoinNoteNamesWhicheverBalancePays() {
        XCTAssertEqual(
            CreateUsernameViewModel.joinBalanceNote(
                canProceed: true, transparentCoversEveryName: false, shieldedOnlyFunding: .standardOnly(matureDuffs: 3_000_000)),
            .shielded(matureDuffs: 3_000_000))
        XCTAssertEqual(
            CreateUsernameViewModel.joinBalanceNote(
                canProceed: true, transparentCoversEveryName: false, shieldedOnlyFunding: nil),
            .dashBalance)
        // Only Shielded covers an existing identity's top-up.
        XCTAssertNil(CreateUsernameViewModel.joinBalanceNote(
            canProceed: true, transparentCoversEveryName: false, transparentPays: false, shieldedOnlyFunding: nil))
    }

    /// The Join DashPay sheet comes before any name is typed: an existing
    /// identity already counts there, and Shielded pays for one short of a
    /// standard name once it covers the shortfall.
    func testJoinSheetKnowsTheExistingIdentityBeforeANameIsTyped() throws {
        let ready = ShieldedIdentityFundingReadiness.Snapshot(
            state: .ready,
            requiredCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
            matureCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
            unspentCredits: ShieldedIdentityFundingReadiness.standardDenominationCredits,
            poolNoteCount: nil)

        let funded = CreateUsernameViewModel.makeForPreview(
            shieldedReadiness: ready, existingIdentityCredits: 100_000_000_000)
        XCTAssertNil(funded.identityTopUpDuffs)
        XCTAssertNil(funded.shieldedOnlyFunding)
        XCTAssertTrue(funded.hasReadyShieldedFunding)
        XCTAssertEqual(funded.identityTopUpDuffsOrStandard, 0)

        let short = CreateUsernameViewModel.makeForPreview(
            shieldedReadiness: ready, existingIdentityCredits: 0)
        XCTAssertNil(short.shieldedOnlyFunding)
        XCTAssertFalse(short.hasReadyShieldedFunding)
        // The privacy page reads the same figure for its text.
        let needed = try XCTUnwrap(short.identityTopUpDuffsOrStandard)
        XCTAssertGreaterThan(needed, 0)
        XCTAssertEqual(short.shieldedTopUpShortfallDuffs, needed)

        let covered = CreateUsernameViewModel.makeForPreview(
            shieldedReadiness: nil, existingIdentityCredits: 0, shieldedTopUpCapacity: .withoutFee(duffs: needed))
        XCTAssertTrue(covered.hasReadyShieldedFunding)
        XCTAssertNil(covered.shieldedTopUpShortfallDuffs)
        XCTAssertNil(covered.shieldedOnlyFunding)

        let none = CreateUsernameViewModel.makeForPreview(shieldedReadiness: ready)
        XCTAssertEqual(
            none.shieldedOnlyFunding,
            .standardOnly(matureDuffs: ShieldedIdentityFundingReadiness.standardDenominationCredits
                / ContestedUsernameFee.Amounts.creditsPerDuff))
        XCTAssertTrue(none.hasReadyShieldedFunding)
        XCTAssertNil(none.identityTopUpDuffsOrStandard)
    }

    /// Rounding up adds nothing to a shortfall that is already whole duffs.
    func testWholeDuffShortfallGainsNoExtraDuff() {
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(for: .needsFunding(shortfallCredits: 5_000_000_000)),
            .short(shortfallDuffs: 5_000_000))
    }

    /// The shared pool reaching its minimum clears the row by itself.
    func testPoolAtMinimumBlocksNothing() {
        let notes = [
            Readiness.Note(value: Readiness.standardDenominationCredits, createdAt: Self.date(hour: 0, minute: 0)),
        ]
        let now = Self.date(hour: 12, minute: 0)
        let below = Readiness.snapshot(
            notes: notes, requiredCredits: Readiness.standardDenominationCredits,
            poolNoteCount: Readiness.minimumPoolNotes - 1, now: now)
        let atMinimum = Readiness.snapshot(
            notes: notes, requiredCredits: Readiness.standardDenominationCredits,
            poolNoteCount: Readiness.minimumPoolNotes, now: now)
        XCTAssertEqual(below.state, .poolTooSmall(current: Readiness.minimumPoolNotes - 1))
        XCTAssertEqual(CreateUsernameViewModel.shieldedCostBlocker(for: below.state), .poolTooSmall(current: Readiness.minimumPoolNotes - 1))
        XCTAssertEqual(atMinimum.state, .ready)
        XCTAssertNil(CreateUsernameViewModel.shieldedCostBlocker(for: atMinimum.state))
    }

    /// Ready notes that add up to exactly the denomination pay for the name.
    func testRestedNotesOfExactlyTheDenominationAreReady() {
        let now = Self.date(hour: 12, minute: 0)
        let rested = now.addingTimeInterval(-Readiness.maturityWindow)
        let notes = [
            Readiness.Note(value: 1_000_000_000, createdAt: rested.addingTimeInterval(-60)),
            Readiness.Note(value: 2_000_000_000, createdAt: rested),
        ]
        let snapshot = Readiness.snapshot(
            notes: notes, requiredCredits: Readiness.standardDenominationCredits, poolNoteCount: nil, now: now)
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.matureCredits, 3_000_000_000)

        let oneCreditShort = Readiness.snapshot(
            notes: notes, requiredCredits: Readiness.standardDenominationCredits + 1, poolNoteCount: nil, now: now)
        XCTAssertEqual(oneCreditShort.state, .needsFunding(shortfallCredits: 1))
    }

    /// A ready snapshot wakes the service when the oldest still-resting note
    /// matures, and not at all once every note has rested.
    func testReadySnapshotWakesWhenTheNextNoteMatures() {
        let now = Self.date(hour: 12, minute: 0)
        let rested = Readiness.Note(
            value: Readiness.standardDenominationCredits,
            createdAt: now.addingTimeInterval(-Readiness.maturityWindow - 60))
        let resting = Readiness.Note(value: 1_000_000_000, createdAt: now.addingTimeInterval(-60))
        let younger = Readiness.Note(value: 1_000_000_000, createdAt: now)

        let snapshot = Readiness.snapshot(
            notes: [rested, resting, younger], requiredCredits: Readiness.standardDenominationCredits,
            poolNoteCount: nil, now: now)
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertEqual(snapshot.nextMaturityAt, resting.createdAt.addingTimeInterval(Readiness.maturityWindow))

        let allRested = Readiness.snapshot(
            notes: [rested], requiredCredits: Readiness.standardDenominationCredits, poolNoteCount: nil, now: now)
        XCTAssertNil(allRested.nextMaturityAt)
    }

    /// A pass that reports no count, or the same count, keeps the last one:
    /// the pool never reads as "0 of the 250 notes".
    func testPoolCountLatchesOnlyANewPositiveTotal() {
        XCTAssertNil(Readiness.poolCountToLatch(reported: 0, latched: 120))
        XCTAssertNil(Readiness.poolCountToLatch(reported: nil, latched: 120))
        XCTAssertNil(Readiness.poolCountToLatch(reported: 120, latched: 120))
        XCTAssertNil(Readiness.poolCountToLatch(reported: 0, latched: nil))
        XCTAssertEqual(Readiness.poolCountToLatch(reported: 300, latched: 120), 300)
        XCTAssertEqual(Readiness.poolCountToLatch(reported: 5, latched: nil), 5)
    }

    /// The Dash balance and Platform Payment sources name the price as a minimum.
    func testGenericCostLineNamesThePriceAsAMinimum() {
        let amount = UInt64(3_000_000).dashAmount.formattedDashAmountWithoutCurrencySymbol
        XCTAssertEqual(
            CreateUsernameViewModel.minimumCostMessage(requiredDuffs: 3_000_000),
            "You need at least \(amount) Dash to create this username")
    }

    private typealias Readiness = ShieldedIdentityFundingReadiness

    private static func time(_ date: Date) -> String {
        DWDateFormatter.sharedInstance.timeOnly(from: date)
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static func date(hour: Int, minute: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 30, hour: hour, minute: minute))!
    }
}

/// The alert text the Create Username form shows for a failed registration it did not hand off.
@MainActor
final class CreateUsernameFailureAlertTests: XCTestCase {
    private typealias Coordinator = DWIdentityRegistrationCoordinator.CoordinatorError

    /// The contest fund is resolved before the PIN: its refusal keeps its own words.
    func testContestFundRefusalKeepsItsOwnText() {
        let refusal = DWIdentityRegistrationCoordinator.contestFundFailure(
            ContestedUsernameFee.UnresolvedProtocolVersion()) as NSError
        XCTAssertEqual(
            CreateUsernameViewModel.registrationFailureMessage(refusal, username: "alice", paidFromShielded: true),
            "Network error. Please check your connection and try again.")
    }

    /// A refusal keeps its own reason, also after a Shielded attempt.
    func testPreflightRefusalKeepsItsOwnTextWhenPaidFromShielded() throws {
        let refusals: [Coordinator] = [
            .noShieldedFallbackAddress, .shieldedPoolTooSmall(currentNotes: 3), .alreadyInFlight, .noWallet,
        ]
        for refusal in refusals {
            XCTAssertEqual(
                CreateUsernameViewModel.registrationFailureMessage(
                    refusal as NSError, username: "alice", paidFromShielded: true),
                try XCTUnwrap(refusal.errorDescription), "\(refusal)")
        }
    }

    /// A raw key-derivation text after a Shielded payment reads as the plain failure.
    func testKeyDerivationWithRawTextReadsPlainWhenPaidFromShielded() {
        let raw = NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "keychain item { }"])
        XCTAssertEqual(
            CreateUsernameViewModel.registrationFailureMessage(
                Coordinator.keyDerivation(raw) as NSError, username: "alice", paidFromShielded: true),
            ShieldedChargedFailureExplanation.plain)
    }
}
