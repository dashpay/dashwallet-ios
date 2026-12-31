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

import Combine
@testable import dashpay
import XCTest

#if DASHPAY
/// «Pay via Core» on Send (pay-contact-from-profile AC-05, AC-06): offered only on Continue's «has not published»
/// refusal while the contact's Core payment channel works, and carrying the DASH amount Send showed (none after Max or
/// with an empty field).
@MainActor
final class SendAmountViewModelPayViaCoreTests: XCTestCase {
    @MainActor
    private final class Balances: ExternalSendBalanceReading {
        func spendableBalance(of source: SendSource) async -> UInt64? { 50_000_000 }
    }

    private final class Fees: SendFeeEstimating {
        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate { .fee(114_141) }
    }

    private final class MaxPlanner: SendMaxPlanning {
        /// Whether a Max plan finds anything; a test turns it off to make the next plan fail.
        var plans = true

        func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
            plans ? .planned(SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)) : .unavailable(reason: nil)
        }
        func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
            -> SendFundingCheck {
            .notChecked
        }
        func fundingLimit(route: SendRoute) async -> SendFundingLimit { .none }
    }

    /// 1 unit of fiat is 0.01 DASH.
    private struct Converter: SendAmountConverting {
        func fiat(forDuffs duffs: UInt64) -> Decimal? { Decimal(duffs) / 1_000_000 }
        func duffs(forFiat fiat: Decimal) -> UInt64? { NSDecimalNumber(decimal: fiat * 1_000_000).uint64Value }
        func fiatText(forDuffs duffs: UInt64) -> String? { "\(duffs / 1_000_000)" }
        func fiatText(forCredits credits: UInt64) -> String? { nil }
    }

    private struct Identity: CurrentIdentityReading {
        func currentIdentity() async -> SelectSourceIdentity? { SelectSourceIdentity(id: "own", username: "me") }
    }

    @MainActor
    private final class NoPlanChecks: ContactSourcePlanChecking {
        func spendableCredits(route: SendRoute) async -> UInt64? { nil }
        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }
        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            nil
        }
    }

    @MainActor
    private final class Contacts: EstablishedContactChecking {
        var held: ContactItem?

        func contact(contactIdentityId: Data) -> ContactItem? {
            held?.contactIdentityId == contactIdentityId ? held : nil
        }
    }

    private let contacts = Contacts()
    private let maxPlanner = MaxPlanner()
    private let contactsChanged = PassthroughSubject<Void, Never>()
    private var logged: [String] = []

    private func alice(channelBroken: Bool = false) -> ContactItem {
        ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                            createdAt: Date(timeIntervalSince1970: 1), paymentChannelBroken: channelBroken)
    }

    private func makeSend(to target: ContactTarget? = nil) throws -> SendAmountViewModel {
        contacts.held = contacts.held ?? alice()
        let destination = Destination(contact: try target ?? XCTUnwrap(ContactTarget(contact: alice())))
        return SendAmountViewModel(
            destination: destination, pinnedSource: nil, balances: Balances(), feeEstimator: Fees(),
            maxPlanner: maxPlanner, converter: Converter(), currentIdentity: Identity(),
            initialRestoreSync: Just(false).eraseToAnyPublisher(),
            initialRestoreSyncNow: { false }, decimalSeparator: ".", contactSmallestFee: { nil },
            contactPlanChecks: NoPlanChecks(), contacts: contacts,
            contactsChanged: contactsChanged.eraseToAnyPublisher(), log: { [weak self] in self?.logged.append($0) })
    }

    private func refused(_ refusal: ContactPrepareRefusal, amount: String = "0.5") async throws
        -> SendAmountViewModel {
        let send = try makeSend()
        await send.load()
        await send.setAmountText(amount)
        send.confirmReportedContactRefusal(refusal)
        return send
    }

    // MARK: - One message, its own action (review-2026-12-11 R4, SCR-04)

    /// A fee or balance read that fails while a refusal is shown keeps the refusal's message and one action under
    /// it: «Pay via Core» where it shows; Try again under a refusal the next Continue may clear, because Continue
    /// waits for the fee (AC-01b); none under one it cannot clear (SCR-04: one message, one action).
    func testOneActionUnderARefusalWhenTheFeeFails() async throws {
        let cases: [(ContactPrepareRefusal, Bool)] = [
            (.notPublished, false), (.couldNotBeChecked, true), (.balance("Not enough"), true),
            (.belowPlanFee(feeCredits: 1_000), true), (.usernameMoved, false),
            (.nameGone, false), (.earlierPaymentMayArrive, false), (.notActiveOnNetwork, false),
        ]
        for (refusal, offered) in cases {
            let send = try await refused(refusal)
            send.confirmReportedFeeFailure()
            send.dismissFeeFailureDialog()
            XCTAssertEqual(send.amountErrorMessage, refusal.message(to: "alice"), "\(refusal)")
            XCTAssertEqual(send.isFeeRetryOffered, offered, "\(refusal)")
            XCTAssertFalse(send.isFeeRetryOffered && send.isPayViaCoreVisible, "\(refusal): one action")
        }
        let plain = try makeSend()
        await plain.load()
        await plain.setAmountText("0.5")
        plain.confirmReportedFeeFailure()
        plain.dismissFeeFailureDialog()
        XCTAssertTrue(plain.isFeeRetryOffered, "with no refusal the fee failure keeps its Try again")
    }

    // MARK: - A person who was not a contact (pay-any-username AC-04, ADR-0131)

    func testNotOfferedToAPersonWhoWasNotAContactWhenPicked() async throws {
        let send = try makeSend(to: ContactTarget(
            identityId: alice().contactIdentityId, username: "alice", displayName: nil))
        await send.load()
        await send.setAmountText("0.5")
        send.confirmReportedContactRefusal(.notPublished)
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    func testAPersonWhoWasNotAContactIsNotCaptionedAsOne() throws {
        XCTAssertEqual(try makeSend().destinationTypeText, "Contact")
        let stranger = try makeSend(to: ContactTarget(
            identityId: alice().contactIdentityId, username: "alice", displayName: nil))
        XCTAssertEqual(stranger.destinationTypeText, "Username")
    }

    // MARK: - When it is offered

    func testOfferedOnHasNotPublishedWhileTheCoreChannelWorks() async throws {
        let send = try await refused(.notPublished)
        XCTAssertTrue(send.isPayViaCoreVisible)
    }

    func testNotOfferedBeforeAnyRefusal() async throws {
        let send = try makeSend()
        await send.load()
        await send.setAmountText("0.5")
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    func testNotOfferedOnAnyOtherRefusal() async throws {
        let others: [ContactPrepareRefusal] = [
            .couldNotBeChecked, .usernameMoved, .nameGone, .earlierPaymentMayArrive,
            .notActiveOnNetwork, .belowPlanFee(feeCredits: 114_140_001), .balance("Not enough"),
        ]
        for refusal in others {
            let send = try await refused(refusal)
            XCTAssertFalse(send.isPayViaCoreVisible, "\(refusal)")
        }
    }

    func testNotOfferedWhenTheCoreChannelIsBroken() async throws {
        contacts.held = alice(channelBroken: true)
        let send = try await refused(.notPublished)
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    /// «has not published» without «Pay via Core» (the Core channel broken) and a failed fee read: Try again is the
    /// one way on (AC-01b).
    func testFeeRetryUnderHasNotPublishedWhenPayViaCoreIsNotOffered() async throws {
        contacts.held = alice(channelBroken: true)
        let send = try await refused(.notPublished)
        send.confirmReportedFeeFailure()
        send.dismissFeeFailureDialog()
        XCTAssertFalse(send.isPayViaCoreVisible)
        XCTAssertTrue(send.isFeeRetryOffered)
    }

    func testNotOfferedWhenTheContactIsNoLongerHeld() async throws {
        let send = try makeSend()
        contacts.held = nil
        await send.load()
        await send.setAmountText("0.5")
        send.confirmReportedContactRefusal(.notPublished)
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    func testDisappearsWhenTheChannelBreaksWhileTheRefusalIsShown() async throws {
        let send = try await refused(.notPublished)
        contacts.held = alice(channelBroken: true)
        contactsChanged.send()
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    func testGoesWithTheRefusalWhenTheAmountChanges() async throws {
        let send = try await refused(.notPublished)
        await send.setAmountText("0.4")
        XCTAssertFalse(send.isPayViaCoreVisible)
    }

    // MARK: - What the tap carries

    func testATapCarriesTheDashAmount() async throws {
        let send = try await refused(.notPublished, amount: "0.5")
        var carried: [UInt64?] = []
        send.onPayViaCore = { carried.append($0) }
        send.payViaCore()
        XCTAssertEqual(carried, [50_000_000])
    }

    func testATapCarriesAFiatAmountAsTheDashItShowed() async throws {
        let send = try makeSend()
        await send.load()
        send.setUnit(.fiat)
        await send.setAmountText("30")
        send.confirmReportedContactRefusal(.notPublished)
        var carried: [UInt64?] = []
        send.onPayViaCore = { carried.append($0) }
        send.payViaCore()
        XCTAssertEqual(carried, [send.amountDuffs])
        XCTAssertEqual(carried, [30_000_000])
    }

    func testATapAfterMaxCarriesNoAmount() async throws {
        let send = try makeSend()
        await send.load()
        await send.tapMax()
        send.confirmReportedContactRefusal(.notPublished)
        var carried: [UInt64?] = []
        send.onPayViaCore = { carried.append($0) }
        send.payViaCore()
        XCTAssertEqual(carried, [nil])
    }

    /// A Max that found no plan on a later read leaves the field empty: the tap carries no amount, never a 0
    /// (#1665 review).
    func testATapAfterAMaxThatFoundNoPlanCarriesNoAmount() async throws {
        let send = try makeSend()
        await send.load()
        await send.tapMax()
        send.confirmReportedContactRefusal(.notPublished)
        maxPlanner.plans = false
        await send.retryFee()
        XCTAssertEqual(send.amountDuffs, 0)
        XCTAssertTrue(send.isPayViaCoreVisible, "the refusal and its action stay")
        var carried: [UInt64?] = []
        send.onPayViaCore = { carried.append($0) }
        logged = []
        send.payViaCore()
        XCTAssertEqual(carried, [nil])
        XCTAssertEqual(logged.filter { $0.contains("Pay via Core tapped") }.last?.contains("empty field"), true,
                       "the log names what was carried")
    }

    /// Never on its own: without the action on screen a tap carries nothing, and no refusal or channel change ends
    /// Send.
    func testNothingIsCarriedWhileTheActionIsNotOffered() async throws {
        let send = try await refused(.couldNotBeChecked)
        var carried: [UInt64?] = []
        send.onPayViaCore = { carried.append($0) }
        send.confirmReportedContactRefusal(.notPublished)
        contacts.held = alice(channelBroken: true)
        contactsChanged.send()
        send.payViaCore()
        XCTAssertTrue(carried.isEmpty)
    }

    func testTheTapLogsItsStepWithoutTheAmountOrTheContact() async throws {
        let send = try await refused(.notPublished, amount: "0.5")
        send.onPayViaCore = { _ in }
        logged = []
        send.payViaCore()
        XCTAssertEqual(logged.count, 1)
        let line = try XCTUnwrap(logged.first)
        XCTAssertTrue(line.contains("Pay via Core"), line)
        for secret in ["0.5", "50000000", "alice", alice().contactIdentityId.hexEncodedString()] {
            XCTAssertFalse(line.contains(secret), "\(secret) in \(line)")
        }
    }
}
#endif
