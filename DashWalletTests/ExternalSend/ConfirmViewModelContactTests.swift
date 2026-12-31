//
//  Created by Roman Chornyi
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

@testable import dashpay
import SwiftDashSDK
import XCTest

#if DASHPAY
/// Confirm for a contact (AC-04, AC-12, AC-14, AC-15): the plan's figures, the privacy line, the caution of a
/// changed address that locks Confirm until acknowledged on this screen, and one send per Confirm.
@MainActor
final class ConfirmViewModelContactTests: XCTestCase {
    private final class Executor: ExternalSendExecuting {
        var change: ShieldedTipRecipientChange = .new
        var stays: IdentityShieldedStays?
        var outcome: SendOutcome = .sent
        private(set) var sends = 0
        private(set) var preparedDestinations: [Destination] = []

        func prepare(
            route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
            destinationOwner: CreditSendDestinationOwner
        ) async throws -> PreparedExternalSend {
            preparedDestinations.append(destination)
            let plan = PlannedShieldedSpend(
                amountCredits: 1_000_000_000, recipientCredits: 1_000_000_000, feeCredits: 114_140_001,
                totalDebitedCredits: 1_114_140_001, digest: Data(repeating: 1, count: 32), nullifiers: [])
            let prepared = PreparedExternalSend(
                route: route, amount: amount, fee: 114_141, isMax: isMax, shieldedPlan: plan,
                plan: .routed(destination: destination))
            prepared.contactRecipientChange = change
            prepared.contactStays = stays
            return prepared
        }

        /// Confirm's Send asks the check of a contact payment here (ADR-0093); false: the prompt is refused.
        var isSendAuthorized = true
        private(set) var authorizations = 0

        func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
            -> ConfirmAuthorization {
            authorizations += 1
            guard isSendAuthorized else { return .promptRefused }
            promptOpens()
            return .authorized
        }

        func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
            sends += 1
            return outcome
        }

        private(set) var discards = 0

        func discard(_ prepared: PreparedExternalSend) {
            discards += 1
        }
    }

    private final class Balances: ExternalSendBalanceReading {
        func spendableBalance(of source: SendSource) async -> UInt64? { 50_000_000 }
    }

    private struct Converter: SendAmountConverting {
        func fiat(forDuffs duffs: UInt64) -> Decimal? { nil }
        func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
        func fiatText(forDuffs duffs: UInt64) -> String? { nil }
        func fiatText(forCredits credits: UInt64) -> String? { nil }
    }

    private let executor = Executor()

    private func makeVM(
        route: SendRoute = .identityShieldedToContact, username: String = "alice", alias: String? = "Alice Smith",
        profileDisplayName: String? = nil
    ) throws -> ConfirmViewModel {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: username,
                                          profileDisplayName: profileDisplayName, alias: alias,
                                          createdAt: Date(timeIntervalSince1970: 1))
        let destination = Destination(contact: try XCTUnwrap(ContactTarget(contact: contact)))
        return ConfirmViewModel(
            request: SendAmountRequest(route: route, destination: destination, amount: 1_000_000, isMax: false,
                                       isOwnIdentityDestination: false),
            recipient: nil, executor: executor, balances: Balances(), converter: Converter())
    }

    func testTheRowsNameTheSourceTheContactAndThePlansExactFee() async throws {
        let vm = try makeVM()
        await vm.start()
        XCTAssertEqual(vm.fromText, "Identity Shielded")
        XCTAssertEqual(vm.toText, "Alice Smith\nalice", "the username on a line of its own: neither breaks mid-word")
        XCTAssertTrue(vm.isFeeExact)
        XCTAssertEqual(vm.feeText, PlatformCreditsFormatter.dashString(114_140_001), "the plan's exact credits")
        XCTAssertEqual(vm.warnings, ["Alice Smith won't see who sent the payment"])
        XCTAssertTrue(vm.isConfirmEnabled)
    }

    /// SCR-07: From names the source as Send does; VoiceOver reads the To row as shown.
    func testShieldedIsNamedAsOnSendAndToIsReadAsShown() async throws {
        let vm = try makeVM(route: .shieldedToContact)
        await vm.start()
        XCTAssertEqual(vm.fromText, "Shielded")
        XCTAssertEqual(vm.toAccessibilityValue, "Alice Smith, alice")
    }

    /// A username held with its «.dash» is shown without it, on the row and to VoiceOver (SCR-07); the payment is
    /// prepared for the full name.
    func testTheUsernameIsShownWithoutItsDashSuffix() async throws {
        let vm = try makeVM(username: "alice.dash")
        await vm.start()
        XCTAssertEqual(vm.toText, "Alice Smith\nalice")
        XCTAssertEqual(vm.toAccessibilityValue, "Alice Smith, alice")
        guard case .dashPayContact(let target) = try XCTUnwrap(executor.preparedDestinations.last).type else {
            return XCTFail("not prepared for a contact")
        }
        XCTAssertEqual(target.username, "alice.dash")
    }

    /// A contact with no name of its own is named «Identity Shielded», the account it is paid on, with its username
    /// without «@» under it, on the row and to VoiceOver (SCR-07, QA Q1); a profile's display name is a name.
    func testAContactWithNoNameOfItsOwnIsNamedIdentityShieldedWithItsUsernameWithoutTheAt() async throws {
        let unnamed = try makeVM(username: "ross11123.dash", alias: nil)
        await unnamed.start()
        XCTAssertEqual(unnamed.toText, "Identity Shielded\nross11123")
        XCTAssertEqual(unnamed.toAccessibilityValue, "Identity Shielded, ross11123")

        let profileNamed = try makeVM(username: "ross11123", alias: nil, profileDisplayName: "Ross")
        await profileNamed.start()
        XCTAssertEqual(profileNamed.toText, "Ross\nross11123")
        XCTAssertEqual(profileNamed.toAccessibilityValue, "Ross, ross11123")

        let repeatsUsername = try makeVM(username: "ross11123.dash", alias: nil, profileDisplayName: "Ross11123")
        await repeatsUsername.start()
        XCTAssertEqual(repeatsUsername.toText, "Identity Shielded\nross11123")
        XCTAssertEqual(repeatsUsername.toAccessibilityValue, "Identity Shielded, ross11123")
    }

    /// MO-1239 AC-3: every contact-payment surface shows the username without «@», named or not — Send's To card,
    /// Confirm's To row, the success screen, and what VoiceOver reads for each.
    func testNoContactPaymentSurfaceShowsTheUsernameAfterAnAt() async throws {
        let contacts: [(alias: String?, profileDisplayName: String?)] = [
            ("Alice Smith", nil), (nil, "asdtest"), (nil, nil), (nil, "@ads2"),
        ]
        for (alias, profileDisplayName) in contacts {
            let vm = try makeVM(username: "ads2.dash", alias: alias, profileDisplayName: profileDisplayName)
            await vm.start()
            let target = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
                idByte: 0xC1, relationship: .established, username: "ads2.dash", profileDisplayName: profileDisplayName,
                alias: alias, createdAt: Date(timeIntervalSince1970: 1))))
            let surfaces = [
                SendAmountViewModel.shortAddress(of: Destination(contact: target)), vm.toText, vm.toAccessibilityValue,
                vm.sentDetails(at: Date(timeIntervalSince1970: 1)).toText,
            ]
            for shown in surfaces {
                XCTAssertFalse(shown.contains("@"), "\(String(describing: alias)), \(String(describing: profileDisplayName)): \(shown)")
                XCTAssertTrue(shown.contains("ads2"), shown)
            }
        }
    }

    /// After a Max, Confirm names what stays on the source, in exact credits, before the payer taps Confirm (AC-06,
    /// SCR-07).
    func testAfterAMaxConfirmNamesWhatStaysOnTheSource() async throws {
        executor.stays = .movable(12_345_000_000)
        let movable = try makeVM(route: .shieldedToContact)
        await movable.start()
        XCTAssertEqual(movable.staysRow?.title, "Stays on Shielded")
        XCTAssertEqual(movable.staysValueText, PlatformCreditsFormatter.dashString(12_345_000_000))

        executor.stays = .unmovableRemainder(90_000_000)
        let unmovable = try makeVM()
        await unmovable.start()
        XCTAssertEqual(unmovable.staysRow?.title, "Stays on Identity Shielded")
        XCTAssertEqual(unmovable.staysValueText, PlatformCreditsFormatter.dashString(90_000_000) + ", cannot be moved")

        // A rest feature 1 could not judge: the amount, without «cannot be moved».
        executor.stays = .notJudged(5_000_000)
        let notJudged = try makeVM()
        await notJudged.start()
        XCTAssertEqual(notJudged.staysRow?.title, "Stays on Identity Shielded")
        XCTAssertEqual(notJudged.staysValueText, PlatformCreditsFormatter.dashString(5_000_000))

        for none in [IdentityShieldedStays?.none, IdentityShieldedStays.none] {
            executor.stays = none
            let vm = try makeVM()
            await vm.start()
            XCTAssertNil(vm.staysRow)
            XCTAssertNil(vm.staysValueText)
        }
    }

    func testNoCautionForANewOrUnchangedRecipient() async throws {
        for change in [ShieldedTipRecipientChange.new, .unchanged] {
            executor.change = change
            let vm = try makeVM()
            await vm.start()
            XCTAssertNil(vm.recipientCaution, "\(change)")
            XCTAssertNil(vm.cautionButtonTitle, "\(change)")
            XCTAssertTrue(vm.isConfirmEnabled, "\(change)")
        }
    }

    func testADoubleTapSendsOnce() async throws {
        let vm = try makeVM()
        await vm.start()
        async let first: Void = vm.confirm()
        async let second: Void = vm.confirm()
        _ = await (first, second)
        XCTAssertEqual(executor.sends, 1)
    }

    /// AC-14: a plan that no longer holds returns to Send to review a new plan, not as a balance that is not enough.
    func testAPlanThatNoLongerHoldsReturnsToSend() async throws {
        executor.outcome = .notSent(.balanceChanged)
        let vm = try makeVM()
        var back: [ConfirmViewModel.BackToSend] = []
        var outcomes: [SendOutcome] = []
        vm.onBackToSend = { back.append($0) }
        vm.onOutcome = { outcomes.append($0) }
        await vm.start()
        await vm.confirm()
        XCTAssertEqual(back, [.planChanged])
        XCTAssertTrue(outcomes.isEmpty, "no result screen")
    }

    /// ADR-0093: the contact payment's check is asked on Confirm's Send; not given, nothing is sent, the plan is
    /// dropped and the payer is back on Send (AC-11).
    func testACheckNotGivenOnSendSendsNothingAndGoesBackToSend() async throws {
        executor.isSendAuthorized = false
        let vm = try makeVM()
        var back: [ConfirmViewModel.BackToSend] = []
        var outcomes: [SendOutcome] = []
        vm.onBackToSend = { back.append($0) }
        vm.onOutcome = { outcomes.append($0) }
        await vm.start()
        XCTAssertEqual(executor.authorizations, 0, "no check before Send")
        await vm.confirm()
        XCTAssertEqual(executor.authorizations, 1)
        XCTAssertEqual(executor.sends, 0, "nothing sent")
        XCTAssertEqual(executor.discards, 1, "the plan is dropped")
        XCTAssertEqual(back, [.cancelled])
        XCTAssertTrue(outcomes.isEmpty, "no result screen")
    }
}
#endif
