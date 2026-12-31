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
import Foundation

/// The success view a `sent` outcome shows.
enum SendSuccessView: Equatable {
    /// A send with a Core transaction (Core → Core): the transaction success screen of the old Send.
    case transactionDetails
    /// Every other send: what it sent, as Confirm showed it, full screen with Close.
    case sendDetails(SendSuccessDetails)
    /// A send with neither a Core transaction nor Confirm's details to show: the sheet closes and a success Toast
    /// shows over Home.
    case toast(message: String)

    static var sentToast: SendSuccessView {
        .toast(message: String(localized: "Sent", comment: "Send › success: toast shown over Home after a payment was sent. Past participle."))
    }
}

/// What the success screen of a send with no Core transaction shows: the send as Confirm showed it, all of it
/// already formatted text, so the screen only lays it out. It is that screen's whole model: the screen has no state
/// and no action but Close.
struct SendSuccessDetails: Equatable {
    let amountDuffs: Int64
    /// A contact payment's amount as its plan sent it, every credit, without the unit (Confirm's
    /// `exactAmountFigure`): drawn in place of `amountDuffs`; nil for every other send.
    var exactAmountFigure: String? = nil
    /// The amount is the estimate of a Max whose payout is what the charged fee leaves: it shows with "~", and its
    /// fiat value too.
    let isAmountEstimate: Bool
    /// What VoiceOver reads for the amount and its fiat value: the figure shown, "about" before an estimate.
    let amountAccessibilityText: String
    /// The amount in fiat at the rate when the send's outcome arrived (Confirm draws it at the live rate too).
    let fiatText: String?
    let fromText: String
    /// The whole recipient, after its name where it has one.
    let toText: String
    /// The fee as Confirm showed it, "~ " before an estimate; nil when Confirm had none.
    let feeText: String?
    /// What VoiceOver reads for the fee, as on Confirm ("about" for an estimate).
    let feeAccessibilityText: String
    let date: Date
    let dateText: String

    /// The same send, sent at `date` (a held lock finished later than Confirm sent).
    func sent(at date: Date) -> SendSuccessDetails {
        SendSuccessDetails(
            amountDuffs: amountDuffs, exactAmountFigure: exactAmountFigure, isAmountEstimate: isAmountEstimate,
            amountAccessibilityText: amountAccessibilityText, fiatText: fiatText, fromText: fromText, toText: toText,
            feeText: feeText, feeAccessibilityText: feeAccessibilityText, date: date,
            dateText: Self.dateText(of: date))
    }

    static func dateText(of date: Date) -> String { DWDateFormatter.sharedInstance.longString(from: date) }

    /// Every digit of a duff amount: the screen states what was sent, so it rounds nothing away (DashUIKit's default
    /// five would show 0.09999774 as 0.1).
    static let amountFractionDigits = 8

    /// The figure `DashUIKit.DashAmount` draws for `duffs` at `amountFractionDigits`, for VoiceOver: DashUIKit keeps
    /// its formatter internal, and the pinned `DashAmount` reads its Dash symbol by the image name.
    static func amountFigure(of duffs: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = .current
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = amountFractionDigits
        formatter.usesGroupingSeparator = true
        let value = Decimal(duffs) / 100_000_000
        return formatter.string(from: value as NSNumber) ?? "\(value)"
    }
}

/// A title and the sentence after it, on one line (a Toast, a message box). The joining is a localized format, so a
/// language can order and punctuate the two its own way.
enum SendOutcomeText {
    static var inProgressTitle: String { String(localized: "Send in progress", comment: "Send › in progress: title of the notice shown while a payment is still being confirmed.") }
    static var inProgressMessage: String {
        String(localized: "Don't send it again. It can take a few minutes to finish.", comment: "Send › in progress: message under 'Send in progress': the payment must not be sent again, it can take a few minutes.")
    }
    /// An entry refused because another payment is running: a payment that never started (so not "in progress"),
    /// or the scanner opened then.
    static var anotherRunningTitle: String { String(localized: "Another payment is in progress", comment: "Send › scan or link: title of the notice shown when a scan or link is opened while another payment is being sent.") }
    static var notStartedMessage: String {
        String(localized: "This payment was not started. Try again once the other one finishes.", comment: "Send › scan or link: message under 'Another payment is in progress': the new payment was not started.")
    }
    /// The scanner refused before any payment was read: there is no "this payment" to speak of.
    static var tryOnceFinishedMessage: String {
        String(localized: "Try again once it finishes.", comment: "External send: the scanner refused while a payment runs")
    }

    static func joined(title: String, message: String) -> String {
        guard !title.isEmpty else { return message }
        let endsSentence = title.last.map { ".!?".contains($0) } ?? false
        return endsSentence
            ? String(localized: "\(title) \(message)",
                     comment: "Send › result notice: a title that already ends a sentence, then the sentence after it. First %@ = the title, second %@ = the message.")
            : String(localized: "\(title). \(message)",
                     comment: "Send › result notice: a title, then the sentence after it. First %@ = the title, second %@ = the message.")
    }
}

/// What Send failed (SCR-10) shows, all of it already localized text.
struct SendFailedContent: Equatable {
    let title: String
    let reason: String
    /// "Nothing was sent. Your money is still in your <source> balance."
    let info: String
    /// Retry only where a repeat can end differently (`NotSentReason.offersRetry`, AC-17).
    var offersRetry = true
}

/// Where a send outcome goes after Confirm (SCR-09, SCR-10).
enum SendOutcomeDestination: Equatable {
    case success(SendSuccessView)
    /// The sheet closes and an info Toast shows over Home; no Retry.
    case infoToast(title: String, message: String)
    /// The lock-held sheet: Finish resumes the lock, Close leaves it for the transaction details.
    case lockHeld(HeldAssetLock)
    /// The only destination with Retry (ADR-0040).
    case sendFailed(SendFailedContent)
}

/// Maps the outcome of a send to its destination (ADR-0040). Pure: the flow shows the destination.
struct SendOutcomeRouter {
    /// `hasTransaction`: the send has a Core transaction the transaction screen can open (only a Core → Core send).
    /// `sentDetails`: the send as Confirm showed it, for every other send.
    func destination(
        for outcome: SendOutcome, request: SendAmountRequest, hasTransaction: Bool = false,
        sentDetails: SendSuccessDetails? = nil
    ) -> SendOutcomeDestination {
        switch outcome {
        case .sent:
            if hasTransaction { return .success(.transactionDetails) }
            // Without what Confirm showed there is nothing to draw, so the Sent Toast shows.
            return .success(sentDetails.map(SendSuccessView.sendDetails) ?? .sentToast)
        case .inFlight:
            return .infoToast(title: SendOutcomeText.inProgressTitle, message: SendOutcomeText.inProgressMessage)
        case .lockHeld(let lock):
            return .lockHeld(lock)
        case .notSent(let reason):
            return .sendFailed(SendFailedContent(
                title: reason == .earlierPaymentMayArrive
                    ? String(localized: "Nothing was sent now", comment: "Send › Send failed sheet: title, this attempt sent nothing; an earlier attempt of the same payment may still reach the recipient.")
                    : String(localized: "Send failed", comment: "Send › Send failed sheet: title, the payment did not go through."),
                reason: reason.localizedMessage(to: request.destination.usernameRecipientName),
                // An earlier payment may be this same one and may already have paid: no claim about the balance.
                // It can come from any source of the wallet, so the line names none.
                info: reason == .earlierPaymentMayArrive
                    ? String(localized: "This payment was not sent. An earlier payment from this wallet may still arrive.", comment: "Send › Send failed sheet: message, this payment was not sent; an earlier payment from this wallet, from any of its balances, may still reach its recipient.")
                    : String(localized: "Nothing was sent. Your money is still in your \(request.route.source.title) balance.", comment: "Send › Send failed sheet: message. %@ = the name of the balance the payment came from, Core, Shielded, Platform or Identity."),
                offersRetry: reason.offersRetry))
        }
    }
}
