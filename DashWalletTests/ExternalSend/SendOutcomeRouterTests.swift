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
import XCTest

/// Where the send outcome goes after Confirm (AC-19, SCR-09, SCR-10, ADR-0040): `sent` to the existing success
/// view of the route, `inFlight` to a Toast without Retry, `notSent` to Send failed with Retry back to Send.
/// The router is the real one; only the outcome and the request are values.
final class SendOutcomeRouterTests: XCTestCase {
    private let router = SendOutcomeRouter()

    private let allReasons: [NotSentReason] = [
        .offline, .rejected, .earlierPaymentPending, .earlierPaymentUnfinished(nil), .signingKeyUnavailable, .belowMinimum,
        .platformRecipient(.retired), .platformRecipient(.notActiveYet), .platformRecipient(.versionUnknown), .failed
    ]
    private let contactReasons: [NotSentReason] = [
        .contact(.addressChanged), .contact(.noAddress), .contact(.requestsNotRead), .contact(.earlierPaymentConfirming)
    ]

    // `SendRoute` is not `CaseIterable`; the list is explicit so a new route is a conscious test change.
    private let allRoutes: [SendRoute] = [
        .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform,
        .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
        .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
        .identityToCore, .identityToPlatform, .identityToIdentity
    ]

    // MARK: - Fixtures

    private func request(_ route: SendRoute = .coreToCore, amount: UInt64 = 150_000_000,
                         isMax: Bool = false) -> SendAmountRequest {
        SendAmountRequest(
            route: route,
            destination: Destination(type: .coreAddress, text: "XdestinationAddress", amountDuffs: 5),
            amount: amount,
            isMax: isMax,
            isOwnIdentityDestination: false)
    }

    private func failed(_ reason: NotSentReason, _ request: SendAmountRequest) -> SendFailedContent? {
        guard case .sendFailed(let content) = router.destination(for: .notSent(reason), request: request) else {
            XCTFail("expected .sendFailed for \(reason)")
            return nil
        }
        return content
    }

    // MARK: - refused beside unfinished earlier payments

    /// The warning takes the place of Send failed; the words of Send failed go along for a host that is gone.
    func testARefusalThatNamesItsLocksOpensTheWarning() throws {
        let refusal = UnfinishedLocksRefusal(
            payment: .topUp(identityId: Data(count: 32)), walletId: Data(count: 32), outPoints: [])
        let request = request(.coreToIdentity)
        let content = try XCTUnwrap(failed(.earlierPaymentUnfinished(nil), request))
        XCTAssertEqual(
            router.destination(for: .notSent(.earlierPaymentUnfinished(refusal)), request: request),
            .unfinishedLocks(refusal, content))
    }

    // MARK: - sent

    private let details = SendSuccessDetails(
        amountDuffs: 150_000_000, isAmountEstimate: false, amountAccessibilityText: "1.5 Dash, € 37.50",
        fiatText: "€ 37.50", fromText: "Shielded balance", toText: "XdestinationAddress",
        feeText: "~ 0.0001 DASH", feeAccessibilityText: "about 0.0001 Dash",
        date: Date(timeIntervalSince1970: 1_796_000_000), dateText: "29 November 2026 at 10:13")

    /// Only a send with a Core transaction has the transaction screen to open (a Core → Core send).
    func testSentWithACoreTransactionShowsTheTransactionSuccessScreen() {
        for route in allRoutes where route.source == .core {
            XCTAssertEqual(
                router.destination(for: .sent, request: request(route), hasTransaction: true, sentDetails: details),
                .success(.transactionDetails), "\(route)")
        }
    }

    /// Every send without a Core transaction, whatever its source (Core → Shielded and Core → Identity included),
    /// shows what Confirm sent.
    func testSentWithoutACoreTransactionShowsTheSendDetailsFromEverySource() {
        for route in allRoutes {
            XCTAssertEqual(
                router.destination(for: .sent, request: request(route), hasTransaction: false, sentDetails: details),
                .success(.sendDetails(details)), "\(route)")
        }
    }

    /// Without what Confirm showed there is nothing to draw: the sheet closes on a Sent Toast.
    func testSentWithoutATransactionOrDetailsShowsTheSentToast() {
        for route in allRoutes {
            XCTAssertEqual(router.destination(for: .sent, request: request(route)), .success(.toast(message: "Sent")),
                           "\(route)")
        }
    }

    /// A held lock that finishes later keeps what Confirm showed and takes the later date.
    func testSentDetailsSentLaterKeepEverythingButTheDate() {
        let later = details.date.addingTimeInterval(600)
        let redated = details.sent(at: later)
        XCTAssertEqual(redated.date, later)
        XCTAssertEqual(redated.dateText, SendSuccessDetails.dateText(of: later))
        XCTAssertEqual(redated.sent(at: details.date), details.sent(at: details.date))
        XCTAssertEqual(redated.amountDuffs, details.amountDuffs)
        XCTAssertEqual(redated.toText, details.toText)
        XCTAssertEqual(redated.feeText, details.feeText)
    }

    /// The success screen states what was sent: no digit of a duff amount is rounded away.
    func testTheAmountFigureKeepsEveryDuff() {
        XCTAssertTrue(SendSuccessDetails.amountFigure(of: 9_999_774).hasSuffix("09999774"),
                      SendSuccessDetails.amountFigure(of: 9_999_774))
        XCTAssertTrue(SendSuccessDetails.amountFigure(of: 1).hasSuffix("00000001"))
    }

    func testOnlyASentOutcomeShowsASuccessScreen() {
        for route in allRoutes {
            for outcome in [SendOutcome.inFlight, .heldRefusal(code: 1), .notSent(.failed)] {
                let destination = router.destination(
                    for: outcome, request: request(route), hasTransaction: true, sentDetails: details)
                if case .success = destination { XCTFail("\(route) \(outcome): \(destination)") }
            }
        }
    }

    /// Retry lives only on Send failed (ADR-0040).
    private func offersRetry(_ destination: SendOutcomeDestination) -> Bool {
        if case .sendFailed(let content) = destination { return content.offersRetry }
        return false
    }

    func testSentNeverOffersRetry() {
        XCTAssertFalse(offersRetry(router.destination(for: .sent, request: request())))
    }

    // MARK: - inFlight

    func testInFlightClosesTheSheetWithTheSendInProgressToast() {
        XCTAssertEqual(
            router.destination(for: .inFlight, request: request()),
            .infoToast(title: "Send in progress",
                       message: "Don't send it again. It can take a few minutes to finish."))
    }

    /// A Shielded spend the network refused while its notes stay held: the notice says why, and offers no Retry.
    func testAHeldRefusalSaysWhyAndNeverOffersRetry() {
        let destination = router.destination(for: .heldRefusal(code: 10_500), request: request(.shieldedToCore))
        XCTAssertEqual(destination, .infoToast(title: "", message: PlatformRefusal.heldSpendMessage(code: 10_500)))
        XCTAssertFalse(offersRetry(destination))
    }

    func testInFlightNeverOffersRetryOnAnyRoute() {
        for route in allRoutes {
            let destination = router.destination(for: .inFlight, request: request(route))
            XCTAssertFalse(offersRetry(destination), "\(route)")
            if case .sendFailed = destination { XCTFail("inFlight must never be a failure: \(route)") }
        }
    }

    // MARK: - lockHeld

    /// A held asset lock opens its own sheet with Finish, never the in-progress Toast or Send failed's Retry.
    func testLockHeldOpensTheLockHeldSheetWithItsLockOnEveryRoute() {
        let lock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x01, count: 32), vout: 2)
        for route in allRoutes {
            let destination = router.destination(for: .lockHeld(lock), request: request(route))
            XCTAssertEqual(destination, .lockHeld(lock), "\(route)")
            XCTAssertFalse(offersRetry(destination), "\(route)")
        }
    }

    // MARK: - The Toast text

    func testTheToastShowsTheTitleBeforeTheMessage() {
        XCTAssertEqual(
            ExternalSendHostController.toastText(
                title: "Send in progress", message: "Don't send it again. It can take a few minutes to finish."),
            "Send in progress. Don't send it again. It can take a few minutes to finish.")
        XCTAssertEqual(ExternalSendHostController.toastText(title: "Done!", message: "All set."), "Done! All set.")
        XCTAssertEqual(ExternalSendHostController.toastText(title: "", message: "All set."), "All set.")
    }

    // MARK: - notSent

    func testNotSentShowsSendFailedWithTheReasonsMessage() {
        for reason in allReasons + contactReasons {
            let content = failed(reason, request())
            XCTAssertEqual(content?.title, "Send failed", "\(reason)")
            XCTAssertEqual(content?.reason, reason.localizedMessage, "\(reason)")
        }
    }

    func testNotSentBelowMinimumShowsItsOwnMessage() {
        XCTAssertEqual(failed(.belowMinimum, request())?.reason,
                       "The amount is below the minimum for this payment. Your funds were not sent.")
    }

    func testNotSentOffersRetry() {
        for reason in allReasons {
            XCTAssertTrue(offersRetry(router.destination(for: .notSent(reason), request: request())), "\(reason)")
        }
    }

    /// The payment is opened anew from the contact, which reads their address again (ADR-0129).
    func testAContactWhoCannotBePaidNowOffersNoRetry() {
        for reason in contactReasons {
            let content = failed(reason, request(.shieldedToContact))
            XCTAssertEqual(content?.offersRetry, false, "\(reason)")
            XCTAssertEqual(content?.info, "Nothing was sent. Your money is still in your Shielded balance.", "\(reason)")
        }
        XCTAssertEqual(Set(contactReasons.map(\.localizedMessage)).count, contactReasons.count)
        XCTAssertEqual(failed(.failed, request(.shieldedToContact))?.offersRetry, true, "another failure of the same payment")
    }

    /// The sheet's own line says it below the reason.
    func testARefusedContactPaymentSaysOnceThatNothingWasSent() throws {
        for reason in contactReasons {
            let content = try XCTUnwrap(failed(reason, request(.shieldedToContact)))
            let shown = "\(content.reason) \(content.info)"
            XCTAssertEqual(shown.components(separatedBy: "Nothing was sent").count, 2, shown)
        }
    }

    /// The earlier payment can be the very one the user is trying again.
    func testAnEarlierPaymentNeverInvitesASecondOne() {
        for reason in [NotSentReason.earlierPaymentPending, .contact(.earlierPaymentConfirming)] {
            let message = reason.localizedMessage
            XCTAssertFalse(message.localizedCaseInsensitiveContains("try again"), message)
            XCTAssertTrue(message.contains("may be the same payment"), message)
            XCTAssertTrue(message.contains("Check History before you pay again"), message)
        }
    }

    func testNotSentNamesTheSourceTheMoneyIsStillIn() {
        let expected: [(SendRoute, String)] = [
            (.coreToShielded, "Core"), (.shieldedToCore, "Shielded"),
            (.platformToIdentity, "Platform"), (.identityToCore, "Identity")
        ]
        for (route, source) in expected {
            XCTAssertEqual(failed(.failed, request(route))?.info,
                           "Nothing was sent. Your money is still in your \(source) balance.", "\(route)")
        }
    }
}
