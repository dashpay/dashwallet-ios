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
                totalDebitedCredits: 1_114_140_001, digest: Data(repeating: 1, count: 32))
            let prepared = PreparedExternalSend(
                route: route, amount: amount, fee: 114_141, isMax: isMax, shieldedPlan: plan,
                plan: .routed(destination: destination))
            prepared.contactRecipientChange = change
            prepared.contactStays = stays
            return prepared
        }

        /// Confirm's Send asks the check of a contact payment here (ADR-0093); false: not given.
        var isSendAuthorized = true
        private(set) var authorizations = 0

        func authorizeSend(_ prepared: PreparedExternalSend) async -> Bool {
            authorizations += 1
            return isSendAuthorized
        }

        func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
            sends += 1
            return outcome
        }

        func discard(_ prepared: PreparedExternalSend) {}
    }

    private final class Balances: ExternalSendBalanceReading {
        func spendableBalance(of source: SendSource) async -> UInt64? { 50_000_000 }
    }

    private struct Converter: SendAmountConverting {
        func fiat(forDuffs duffs: UInt64) -> Decimal? { nil }
        func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
        func fiatText(forDuffs duffs: UInt64) -> String? { nil }
    }

    private let executor = Executor()
    private let previous = ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                                address: Data(repeating: 0xD3, count: 43))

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
        XCTAssertEqual(vm.toText, "Alice Smith\n@alice", "the username on a line of its own: neither breaks mid-word")
        XCTAssertTrue(vm.isFeeExact)
        XCTAssertEqual(vm.feeText, UInt64(114_141).formattedDashAmount)
        XCTAssertEqual(vm.warnings, ["This contact won't see who sent the payment"])
        XCTAssertTrue(vm.isConfirmEnabled)
    }

    /// SCR-07: From names the source as Send does; VoiceOver reads the To row as shown.
    func testShieldedIsNamedAsOnSendAndToIsReadAsShown() async throws {
        let vm = try makeVM(route: .shieldedToContact)
        await vm.start()
        XCTAssertEqual(vm.fromText, "Shielded")
        XCTAssertEqual(vm.toAccessibilityValue, "Alice Smith, @alice")
    }

    /// A username held with its «.dash» is shown without it, on the row and to VoiceOver (SCR-07); the payment is
    /// prepared for the full name.
    func testTheUsernameIsShownWithoutItsDashSuffix() async throws {
        let vm = try makeVM(username: "alice.dash")
        await vm.start()
        XCTAssertEqual(vm.toText, "Alice Smith\n@alice")
        XCTAssertEqual(vm.toAccessibilityValue, "Alice Smith, @alice")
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
        XCTAssertEqual(profileNamed.toText, "Ross\n@ross11123")
        XCTAssertEqual(profileNamed.toAccessibilityValue, "Ross, @ross11123")

        let repeatsUsername = try makeVM(username: "ross11123.dash", alias: nil, profileDisplayName: "Ross11123")
        await repeatsUsername.start()
        XCTAssertEqual(repeatsUsername.toText, "Identity Shielded\nross11123")
        XCTAssertEqual(repeatsUsername.toAccessibilityValue, "Identity Shielded, ross11123")
    }

    /// After a Max, Confirm names what stays on the source before the payer taps Confirm (AC-06, SCR-07).
    func testAfterAMaxConfirmNamesWhatStaysOnTheSource() async throws {
        executor.stays = .movable(12_345_000_000)
        let movable = try makeVM(route: .shieldedToContact)
        await movable.start()
        XCTAssertEqual(movable.staysRow?.title, "Stays on Shielded")
        XCTAssertEqual(movable.staysValueText, UInt64(12_345_000).formattedDashAmount)

        executor.stays = .unmovableRemainder(90_000_000)
        let unmovable = try makeVM()
        await unmovable.start()
        XCTAssertEqual(unmovable.staysRow?.title, "Stays on Identity Shielded")
        XCTAssertEqual(unmovable.staysValueText, UInt64(90_000).formattedDashAmount + ", cannot be moved")

        // A rest feature 1 could not judge: the amount, without «cannot be moved».
        executor.stays = .notJudged(5_000_000)
        let notJudged = try makeVM()
        await notJudged.start()
        XCTAssertEqual(notJudged.staysRow?.title, "Stays on Identity Shielded")
        XCTAssertEqual(notJudged.staysValueText, UInt64(5_000).formattedDashAmount)

        for none in [IdentityShieldedStays?.none, IdentityShieldedStays.none] {
            executor.stays = none
            let vm = try makeVM()
            await vm.start()
            XCTAssertNil(vm.staysRow)
            XCTAssertNil(vm.staysValueText)
        }
    }

    func testAChangedAddressLocksConfirmUntilAcknowledged() async throws {
        executor.change = .changed(previous: previous)
        let vm = try makeVM()
        await vm.start()
        XCTAssertTrue(vm.warnings.contains(
            "This contact's address changed since you last paid them. Check with them before you send."))
        XCTAssertTrue(vm.hasAddressCaution)
        XCTAssertFalse(vm.isConfirmEnabled)
        vm.acknowledgeAddressCaution()
        XCTAssertTrue(vm.isCautionAcknowledged)
        XCTAssertTrue(vm.isConfirmEnabled)
    }

    func testANewConfirmAsksAgain() async throws {
        executor.change = .changed(previous: previous)
        let first = try makeVM()
        await first.start()
        first.acknowledgeAddressCaution()
        let second = try makeVM()
        await second.start()
        XCTAssertFalse(second.isConfirmEnabled)
    }

    func testNoCautionForANewOrUnchangedRecipient() async throws {
        for change in [ShieldedTipRecipientChange.new, .unchanged] {
            executor.change = change
            let vm = try makeVM()
            await vm.start()
            XCTAssertFalse(vm.hasAddressCaution, "\(change)")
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
}
#endif
