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
import Foundation
import SwiftDashSDK

/// SCR-06 Confirm and SCR-08 Sending: prepares the exact send, shows From, To, the fee (exact or an estimate, by
/// route), the total and every warning for the pair, and on the Send tap asks for the PIN for the whole debit, then
/// sends (ADR-0093). Nothing is broadcast before it.
@MainActor
final class ConfirmViewModel: ObservableObject {
    enum State: Equatable {
        case preparing
        case ready
        /// Send was tapped and its refusals that need no PIN run (`ExternalSendExecuting.authorize`): Send is busy,
        /// Cancel is hidden and the sheet cannot be swiped away.
        case checking
        /// The PIN / biometric prompt is up: Send is off, Cancel stays.
        case authorizing
        case sending
    }

    /// Why the sheet closes back onto Send, which keeps everything the holder entered.
    enum BackToSend: Equatable {
        case cancelled
        /// The binding fee no longer fits the balance: Send recomputes Max.
        case balanceNotEnough
        /// Only coins still confirming would fund the Core lock: Send says so under a typed amount and plans a Max
        /// again, whose plan says the same.
        case fundsStillConfirming(confirmingDuffs: UInt64, nothingUsableYet: Bool)
        /// The binding fee or the balance could not be read: Send shows that the fee could not be calculated, with
        /// Try again.
        case feeFailed
        /// A restored wallet's first sync started running: Send shows its sync note and keeps Continue off.
        case initialRestoreSync
        /// A typed Shielded amount was refused at planning: Send shows its reason under the amount and keeps Continue
        /// off only where the refusal says so (`ShieldedRefusal.blocksContinue`).
        case amountRefused(ShieldedRefusal)
        /// Continue for a contact was refused, with nothing held or recorded (pay-contact-shielded).
        case contactRefused(ContactPrepareRefusal)
        /// A contact payment's plan no longer held at Confirm, with nothing sent: Send reviews a new plan for the
        /// same amount (AC-14).
        case planChanged
        /// The source is held after a transfer, with nothing planned: Send reads it again and says it is not read.
        case sourceHeld
        /// A Core top-up's owner (the Current identity or someone else's) could not be confirmed: Send says it cannot
        /// check the identity now, with Try again, which reads the Current identity again.
        case identityUnverified
    }

    /// One line of the warning card.
    struct Warning: Identifiable, Equatable {
        enum Style: Equatable {
            case info
            /// A delay: the withdrawal or the processing time.
            case delay
            /// The amount and the destination become public.
            case publicExposure
            /// The send can go on, with a cost the holder should know.
            case caution
        }

        let id: Int
        let style: Style
        let title: String
        let subtitle: String?

        var text: String { subtitle.map { title + "\n" + $0 } ?? title }
    }

    @Published private(set) var state: State = .preparing
    /// A Core asset-lock send is still waiting for the network's proof of its lock: the sheet explains the wait and
    /// offers Close, which hands the flow `inFlight` while the send finishes.
    @Published private(set) var isWaitingForNetwork = false
    @Published private(set) var warningItems: [Warning] = []
    /// The To row shows the whole recipient instead of the short one.
    @Published private(set) var isRecipientExpanded = false
    /// What a username payment's recipient calls for against the one on file (AC-13): Confirm stays off until
    /// acknowledged. The address caution is set only with `cautionAddress`: it never asks to check what is not shown.
    @Published private(set) var recipientCaution: ConfirmWarning?
    /// The payer acknowledged the caution on this Confirm; a new Confirm asks again (OD-31).
    @Published private(set) var isCautionAcknowledged = false
    /// The shielded address the reviewed contact payment pays, encoded for the active network, while the caution is
    /// shown: the address it asks the payer to check (AC-12); nil otherwise.
    @Published private(set) var cautionAddress: String?
    /// After a contact payment's Max: «Stays on <source>» with what stays, «cannot be moved» for an unmovable rest
    /// that feature 1 judged on a sweep of the payment plan's input; a plain amount when feature 1 did not judge it,
    /// judged another input or found nothing staying while more credits are read (AC-06, SCR-07); nil when nothing
    /// stays.
    @Published private(set) var staysRow: IdentityShieldedReviewViewModel.StaysRow?
    /// What `staysRow` names.
    private var stays: IdentityShieldedStays?
    /// The binding fee in DASH (an identity's credits converted); nil until prepared.
    @Published private var feeDuffs: UInt64?
    /// The prepared amount or fee was rounded to duffs from the plan's credits: fee and total show as an estimate.
    @Published private var isPreparedRounded = false
    /// The prepared amount itself (a Max's sweep) was rounded down to duffs: the amount shows as an estimate.
    @Published private var isPreparedAmountRounded = false
    /// A contact payment's SDK plan once prepared: the sheet shows its credits exactly, as the Identity Shielded review
    /// does (MO-1240 AC-1); nil before and on every other route.
    private var contactPlan: PlannedShieldedSpend?
    /// The amount the sheet shows in duffs: the request's (a contact payment shows its plan's credits instead).
    private var shownAmount: UInt64 { request.amount }
    /// The running preparation: closing the sheet cancels it, and a plan that lands afterwards is discarded.
    private var preparation: Task<Void, Never>?

    /// Called when the sheet closes onto Send.
    var onBackToSend: ((BackToSend) -> Void)?
    /// Called once with the outcome of the send; routing it is the flow's.
    var onOutcome: ((SendOutcome) -> Void)?
    /// Called once with the outcome of a send the holder closed while it waited on the network: they were told it
    /// is in progress, and how it ended is still theirs to see.
    var onLateOutcome: ((SendOutcome) -> Void)?

    private let request: SendAmountRequest
    private let recipient: IdentityRecipient?
    private let executor: ExternalSendExecuting
    private let balances: ExternalSendBalanceReading
    private let converter: SendAmountConverting
    private var prepared: PreparedExternalSend?
    private var hasStarted = false
    private(set) var isClosed = false
    /// Close was tapped while the send went on: its outcome goes to `onLateOutcome`, not to the flow.
    private var isReleasedWhileSending = false
    /// The send returned: its outcome is handed on, and Close no longer hands on `inFlight`.
    private var isSendFinished = false

    init(request: SendAmountRequest, recipient: IdentityRecipient?, executor: ExternalSendExecuting,
         balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
         converter: SendAmountConverting = LiveSendAmountConverter()) {
        self.request = request
        self.recipient = request.destination.type == .identityID ? recipient : nil
        self.executor = executor
        self.balances = balances
        self.converter = converter
    }

    // MARK: - What the sheet shows

    var amountText: String {
        contactPlan.map { PlatformCreditsFormatter.dashString($0.recipientCredits) } ?? shownAmount.formattedDashAmount
    }
    /// A contact payment's amount as its plan sends it, every credit, without the unit (the sheet draws the Dash
    /// symbol): drawn in place of `amountDuffs`; nil on every other route.
    var exactAmountFigure: String? { contactPlan.map { PlatformCreditsFormatter.numberString($0.recipientCredits) } }
    /// The amount is an estimate of the plan's credits, rounded to duffs: the sheet marks it "~".
    var isAmountEstimate: Bool { isPreparedAmountRounded }
    /// What VoiceOver reads for an estimated amount ("about"); nil for an exact one, read as shown.
    var amountAccessibilityLabel: String? {
        guard isAmountEstimate else { return nil }
        guard let fiat = amountFiatText else {
            return String(localized: "about \(amountText)", comment: "Send › Confirm sheet: VoiceOver label of an estimated amount. 'about' means approximately. %@ = a Dash amount with its currency, or its value in the local currency.")
        }
        // One format, so a translation can order the amount and its fiat value.
        let format = String(localized: "about %1$@, %2$@", comment: "Send › Confirm sheet: VoiceOver label of an estimated amount. First %1$@ = the Dash amount with its currency, second %2$@ = its value in the local currency.")
        return String(format: format, amountText, fiat)
    }
    var amountDuffs: Int64 { Int64(clamping: shownAmount) }
    /// The amount in fiat; a contact payment's from its plan's credits, as the Identity Shielded review's.
    var amountFiatText: String? {
        guard let contactPlan else { return converter.fiatText(forDuffs: shownAmount) }
        return converter.fiatText(forCredits: contactPlan.recipientCredits)
    }
    /// A contact payment names its source as Send does (SCR-07); #1358's shielded routes say «Shielded balance».
    var fromText: String {
        request.route.source == .shielded && !request.isContactPayment
            ? String(localized: "Shielded balance", comment: "Send › Confirm sheet: value of the From row when paying from the private Shielded balance. Shielded is an adjective used as a name.")
            : request.route.source.title
    }

    /// The address, short, or whole once expanded (`toggleRecipient`); an Identity ID shows its username (or "Your
    /// identity"), a link its label and a payment request its merchant before it. A contact shows its title, and its
    /// username on a line of its own, so neither breaks mid-word (SCR-07); with the changed-address caution also the
    /// whole address the payment pays, on a line of its own, expanded or not (`cautionAddress`, AC-12).
    var toText: String {
        if case .dashPayContact(let target) = request.destination.type {
            let contact = SendAmountViewModel.contactTitle(of: target) + "\n" + target.shownUsername
            return cautionAddress.map { contact + "\n" + $0 } ?? contact
        }
        return named(isRecipientExpanded
            ? SendAmountViewModel.fullAddress(of: request.destination)
            : SendAmountViewModel.shortAddress(of: request.destination))
    }

    /// The recipient as the success screen names it: a contact as this sheet's To row shows it (its name, its username
    /// and, with the changed-address caution, the address the payment paid); any other recipient in full.
    private var sentToText: String {
        if case .dashPayContact = request.destination.type { return toText }
        return named(SendAmountViewModel.fullAddress(of: request.destination))
    }

    /// The send as this sheet shows it, sent at `date`: the success screen of a send with no Core transaction.
    func sentDetails(at date: Date) -> SendSuccessDetails {
        // Also where this sheet showed the amount as an estimate (a rounded sweep).
        let isAmountEstimate = Self.recipientGetsAnEstimate(request.route, isMax: request.isMax)
            || isPreparedAmountRounded
        let figure = exactAmountFigure ?? SendSuccessDetails.amountFigure(of: amountDuffs)
        let spoken = String(localized: "\(figure) DASH", comment: "Send › Confirm sheet: VoiceOver label of a Dash amount. %@ = the amount as a number, e.g. 0.5. DASH is the currency code, keep it.")
        let about: (String) -> String = { isAmountEstimate ? String(localized: "about \($0)", comment: "Send › Confirm sheet: VoiceOver label of an estimated amount. 'about' means approximately. %@ = a Dash amount with its currency, or its value in the local currency.") : $0 }
        return SendSuccessDetails(
            amountDuffs: amountDuffs, exactAmountFigure: exactAmountFigure, isAmountEstimate: isAmountEstimate,
            amountAccessibilityText: [about(spoken), amountFiatText.map(about)].compactMap { $0 }.joined(separator: ", "),
            fiatText: amountFiatText.map { isAmountEstimate ? "~ " + $0 : $0 }, fromText: fromText,
            toText: sentToText, feeText: feeText,
            feeAccessibilityText: feeAccessibilityValue, date: date, dateText: SendSuccessDetails.dateText(of: date))
    }

    /// Whether the recipient may get another amount than the one this sheet shows, beyond a credit's rounding to
    /// whole duffs: the success screen then marks the amount "~" and reads it "about".
    static func recipientGetsAnEstimate(_ route: SendRoute, isMax: Bool) -> Bool {
        switch route {
        case .coreToIdentity:
            // The identity is credited the whole lock, the amount plus what its fee reserve leaves.
            return true
        case .coreToShielded:
            // A Max shields what the SDK's drain picks at build time; the preview it was shown from binds no amount.
            return isMax
        case .coreToCore, .coreToPlatform, .shieldedToCore, .shieldedToShielded, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity, .shieldedToContact, .identityShieldedToContact:
            // The amount shown is the recipient's, the fee paid apart: a withdrawal to Core carries its Core fee on top
            // (`WithdrawalCoreFee`). A Platform → Core Max submits the amount Confirm showed, or nothing when the
            // SDK's maximum moved (`platformMaxRefusal`); the transition fee is reserved on top of it.
            return false
        }
    }

    /// What VoiceOver reads for the To row: the whole recipient, expanded or not; a contact's name, then its username,
    /// then, with the changed-address caution, the address the payment pays, as the row shows them.
    var toAccessibilityValue: String {
        if case .dashPayContact(let target) = request.destination.type {
            let contact = SendAmountViewModel.contactTitle(of: target) + ", " + target.shownUsername
            return cautionAddress.map { contact + ", " + $0 } ?? contact
        }
        return named(SendAmountViewModel.fullAddress(of: request.destination))
    }

    /// Whether the fee shown is the one the send pays; otherwise fee and total are an estimate marked "~". A contact
    /// payment's are its plan's own credits.
    var isFeeExact: Bool { contactPlan != nil || request.route.isFeeExact && !isPreparedRounded }

    /// The fee in DASH, "~ " before an estimate; a contact payment's plan fee in credits; nil while preparing.
    var feeText: String? {
        if let contactPlan { return PlatformCreditsFormatter.dashString(contactPlan.feeCredits) }
        return feeDuffs.map { estimateMark + $0.formattedDashAmount }
    }

    /// The total in DASH; a contact payment's plan debit in credits.
    var totalText: String? {
        if let contactPlan { return PlatformCreditsFormatter.dashString(contactPlan.totalDebitedCredits) }
        return feeDuffs.map { estimateMark + (shownAmount + $0).formattedDashAmount }
    }

    /// What VoiceOver reads for the fee and the total: "about" in place of "~".
    var feeAccessibilityValue: String { spoken(feeDuffs, feeRowText) }
    var totalAccessibilityValue: String { spoken(feeDuffs.map { shownAmount + $0 }, totalRowText) }

    var feeRowText: String { feeText ?? Self.calculating }
    var totalRowText: String { totalText ?? Self.calculating }

    var warnings: [String] { warningItems.map(\.text) }

    /// The value of the «Stays on» row: the amount, «<amount>, cannot be moved» for an unmovable rest (SCR-07), as one
    /// localizable text.
    var staysValueText: String? {
        guard let row = staysRow, let stays else { return nil }
        switch stays {
        case .none: return nil
        case .movable, .notJudged: return row.amountText
        case .unmovableRemainder:
            return String.localizedStringWithFormat(
                String(localized: "%@, cannot be moved",
                       comment: "Send › Confirm sheet, private payment to a contact: value of the Stays on row after Max. %@ = a Dash amount that stays and cannot be moved."),
                row.amountText)
        }
    }

    var isConfirmEnabled: Bool { state == .ready && (recipientCaution == nil || isCautionAcknowledged) }
    /// Send's checks run: the button shows busy.
    var isChecking: Bool { state == .checking }
    /// The send runs: the money may already be moving.
    var isSendRunning: Bool { state == .sending }

    var isCancelVisible: Bool {
        switch state {
        case .preparing, .ready, .authorizing: return true
        case .checking, .sending: return false
        }
    }

    var isDismissLocked: Bool {
        switch state {
        case .checking, .sending: return true
        case .preparing, .ready, .authorizing: return false
        }
    }

    // MARK: - Actions

    /// Prepares the send, before the sheet is shown; runs once. It stays `.preparing` when the
    /// holder was sent back to Send.
    func start() async {
        guard !hasStarted else { return }
        hasStarted = true
        let preparation = Task { await prepare() }
        self.preparation = preparation
        await preparation.value
    }

    /// Whether a tap on the To row shows more of the recipient: a contact's row shows all it has.
    var isRecipientExpandable: Bool { !request.isContactPayment }

    func toggleRecipient() {
        isRecipientExpanded.toggle()
    }

    // swiftlint:disable line_length
    /// The label of the button that acknowledges `recipientCaution`; nil without one.
    var cautionButtonTitle: String? {
        switch recipientCaution {
        case .contactAddressChanged:
            return String(localized: "I checked the new address", comment: "Send › Confirm sheet, private payment to a contact: button that confirms the user checked the contact's changed shielded address.")
        case .contactNewOwner:
            return String(localized: "I checked the new owner", comment: "Send › Confirm sheet, private payment to a username: button that confirms the user checked that the username belongs to a different person now.")
        case .contactMayHaveBeenPaid:
            return String(localized: "I checked History", comment: "Send › Confirm sheet, private payment to a username: button that confirms the user checked History for an earlier payment.")
        case .shieldedMadePublic, .shieldedNotInstant, .wrongAddressReminder, .processingTime, .emptyingCoreBalance,
             .contactWontSeePayer, nil:
            return nil
        }
    }
    // swiftlint:enable line_length

    /// The tap on the caution's button: it counts for this Confirm only.
    func acknowledgeCaution() {
        guard recipientCaution != nil else { return }
        isCautionAcknowledged = true
    }

    /// Runs the refusals that need no PIN (`.checking`), asks for the PIN for the whole debit (`.authorizing`), then
    /// sends. A refusal before the prompt is the send's outcome; a prompt the holder cancelled or failed sends nothing,
    /// releases the prepared send and goes back to Send, where Continue prepares it again (ADR-0093). A sheet closed
    /// meanwhile reports nothing.
    func confirm() async {
        guard isConfirmEnabled, let prepared else { return }
        state = .checking
        let authorization = await executor.authorize(prepared, promptOpens: { [weak self] in
            guard let self, state == .checking, self.prepared === prepared else { return }
            state = .authorizing
        })
        // The sheet was closed while the checks or the prompt ran: Cancel or the flow already discarded the send.
        guard !isClosed, self.prepared === prepared else { return }
        switch authorization {
        case .authorized:
            break
        case .refused(let outcome):
            // The executor discarded the send and wrote its outcome line.
            self.prepared = nil
            // A contact payment's plan no longer held, nothing was sent: Send reviews a new plan (AC-14, ADR-0007).
            if case .notSent(.balanceChanged) = outcome, request.isContactPayment {
                backToSend(.planChanged)
                return
            }
            // A Core top-up whose identity's owner no longer verifies goes back to Send's identity line, before the PIN.
            if case .notSent(.identityUnverified) = outcome {
                backToSend(.identityUnverified)
                return
            }
            isClosed = true
            onOutcome?(outcome)
            return
        case .promptRefused:
            executor.discard(prepared)
            self.prepared = nil
            backToSend(.cancelled)
            return
        case .abandoned:
            return
        }
        state = .sending
        self.prepared = nil
        prepared.onSlowNetwork = { [weak self] in
            guard let self, !self.isSendFinished else { return }
            self.isWaitingForNetwork = true
        }
        let outcome = await executor.send(prepared)
        // One outcome per send: from here Close cannot hand on `inFlight` after the real one.
        isSendFinished = true
        isWaitingForNetwork = false
        guard !isReleasedWhileSending else {
            onLateOutcome?(outcome)
            return
        }
        // A contact payment's plan no longer held, nothing was sent: Send reviews a new plan for the same amount, with
        // no result screen (AC-14, ADR-0007).
        if case .notSent(.balanceChanged) = outcome, request.isContactPayment {
            backToSend(.planChanged)
            return
        }
        // A Max not confirmed at send (`.balanceChanged`) is an outcome like any other: Send failed says why, and the
        // flow plans the Max again behind it.
        onOutcome?(outcome)
    }

    /// Leaves a send that waits for the network: the flow shows it as in progress (it finishes on its own, ADR-0040)
    /// and the send's own result, when it comes, goes to `onLateOutcome`.
    func closeWhileWaitingForNetwork() {
        guard state == .sending, isWaitingForNetwork, !isReleasedWhileSending, !isSendFinished else { return }
        isReleasedWhileSending = true
        onOutcome?(.inFlight)
    }

    /// The holder's Cancel: discards the prepared send and returns to Send. Does nothing while Send's checks run,
    /// while sending, or once the sheet went back.
    func cancel() {
        switch state {
        case .preparing, .ready, .authorizing: break
        case .checking, .sending: return
        }
        guard !isClosed else { return }
        preparation?.cancel()
        if let prepared {
            executor.discard(prepared)
            self.prepared = nil
        }
        backToSend(.cancelled)
    }

    /// The flow left this sheet (Back, a close, a dismissal of the host): discards the prepared send and reports
    /// nothing, in every state but a running send. Send's checks that are still running end as abandoned
    /// (`ConfirmAuthorization.abandoned`), with no prompt.
    func close() {
        guard state != .sending, !isClosed else { return }
        preparation?.cancel()
        if let prepared {
            executor.discard(prepared)
            self.prepared = nil
        }
        isClosed = true
    }

    /// The one way back to Send: it closes the sheet first, so it hands on one reason, once.
    private func backToSend(_ reason: BackToSend) {
        guard !isClosed else { return }
        isClosed = true
        onBackToSend?(reason)
    }

    #if DEBUG
    /// Lets a SwiftUI preview show a state without the executor and the balance readers.
    func setPreview(state: State, feeDuffs: UInt64?, warnings: [Warning] = [], waitingForNetwork: Bool = false,
                    amountRounded: Bool = false, stays: IdentityShieldedStays? = nil, cautionAddress: String? = nil,
                    caution: ConfirmWarning? = nil, contactPlan: PlannedShieldedSpend? = nil) {
        self.state = state
        self.contactPlan = contactPlan
        self.cautionAddress = cautionAddress
        recipientCaution = cautionAddress != nil ? .contactAddressChanged : caution
        isPreparedRounded = amountRounded
        isPreparedAmountRounded = amountRounded
        self.stays = stays
        staysRow = stays?.row(sourceName: fromText)
        isWaitingForNetwork = waitingForNetwork
        self.feeDuffs = feeDuffs
        warningItems = warnings
    }
    #endif

    // MARK: - Internals

    private static let calculating = String(localized: "Calculating…", comment: "Send › Confirm sheet: value of the Network fee row while the fee is still being worked out. Present participle.")

    private var isIdentitySource: Bool { request.route.source == .identity }

    private func named(_ address: String) -> String {
        guard let name = recipient.flatMap({ SendAmountViewModel.recipientName(for: $0, isOwn: request.isOwnIdentityDestination) })
            ?? SendAmountViewModel.label(of: request.destination) else { return address }
        return name + " · " + address
    }

    private var estimateMark: String { isFeeExact ? "" : "~ " }

    private func spoken(_ duffs: UInt64?, _ shown: String) -> String {
        guard !isFeeExact, let duffs else { return shown }
        return String(localized: "about \(duffs.formattedDashAmount)", comment: "Send › Confirm sheet: VoiceOver label of an estimated amount. 'about' means approximately. %@ = a Dash amount with its currency, or its value in the local currency.")
    }

    private func prepare() async {
        let amount = isIdentitySource
            ? request.amount * PlatformPaymentIdentityFundingPolicy.creditsPerDuff : request.amount
        do {
            let result = try await executor.prepare(
                route: request.route, destination: request.destination, amount: amount, isMax: request.isMax,
                sweepCredits: request.sweepCredits, destinationOwner: request.destinationOwner)
            guard !isClosed else {
                executor.discard(result)
                return
            }
            prepared = result
            feeDuffs = isIdentitySource ? AmountRules.dashValue(of: result.fee) : result.fee
            let reserveCheck = await identityReserveCheck(fee: result.fee)
            guard !isClosed else { return }
            // An Identity send is offered only while the balance read after preparing pays it: an amount it no longer
            // pays goes back to Send as not enough, and a balance that cannot be read as the fee failure. An Identity
            // Max also keeps the DashPay reserve (Send plans it again); a typed amount below it is only warned.
            let refused = reserveCheck == nil || reserveCheck == .notEnough
                || request.isMax && reserveCheck == .okWithReserveWarning
            if isIdentitySource, refused {
                executor.discard(result)
                prepared = nil
                backToSend(reserveCheck == nil ? .feeFailed : .balanceNotEnough)
                return
            }
            isPreparedRounded = result.isRounded
            isPreparedAmountRounded = result.isAmountRounded
            // A contact payment shows its plan's credits: what arrives, the fee and the debit (MO-1240 AC-1, SCR-07).
            if request.isContactPayment { contactPlan = result.shieldedPlan }
            guard takeRecipientCaution(of: result) else { return }
            stays = result.contactStays
            staysRow = result.contactStays?.row(sourceName: fromText)
            warningItems = makeWarnings(reserveCheck: reserveCheck)
            guard !isClosed else { return }
            state = .ready
        } catch let error as ExternalSendError {
            handle(error)
        } catch let refusal as ContactPrepareRefusal {
            backToSend(.contactRefused(refusal))
        } catch {
            handle(.feeUnavailable)
        }
    }

    /// A username payment whose recipient differs from the one on file for the paying source, or may have been paid
    /// already, shows its caution (AC-13). The address caution asks the payer to check that address, so one that
    /// cannot be shown is not offered: nothing was sent, and Send's next Continue reads and plans again. False when
    /// it went back to Send.
    private func takeRecipientCaution(of result: PreparedExternalSend) -> Bool {
        guard let change = result.contactRecipientChange, let review = result.contactPayment,
              let caution = ConfirmWarning.recipientCaution(
                  for: change, payee: review.expectedRecipient.identityId)
        else { return true }
        if caution == .contactAddressChanged {
            guard let address = Bech32m.shieldedDisplayAddress(
                raw43: review.expectedRecipient.address, mainnet: WalletEnvironment.isMainnet) else {
                DWLogger.log("Contact payment Confirm: the changed address cannot be shown, not offered")
                executor.discard(result)
                prepared = nil
                backToSend(.contactRefused(.couldNotBeChecked))
                return false
            }
            cautionAddress = address
        }
        recipientCaution = caution
        return true
    }

    private func handle(_ error: ExternalSendError) {
        switch error {
        case .authenticationCancelled, .authenticationFailed:
            // Preparing asks for no PIN (Confirm's Send does): a seam that still reports a prompt sent nothing.
            backToSend(.cancelled)
        case .balanceNotEnough:
            backToSend(.balanceNotEnough)
        case let .fundsStillConfirming(confirming, nothingUsableYet):
            backToSend(.fundsStillConfirming(confirmingDuffs: confirming, nothingUsableYet: nothingUsableYet))
        case .feeUnavailable, .balanceUnavailable:
            backToSend(.feeFailed)
        case .initialRestoreSync:
            backToSend(.initialRestoreSync)
        case .amountRefused(let refusal):
            backToSend(.amountRefused(refusal))
        case .identityUnverified:
            backToSend(.identityUnverified)
        case .refused(let reason):
            guard !isClosed else { return }
            isClosed = true
            onOutcome?(.notSent(reason))
        case .sourceHeld:
            backToSend(.sourceHeld)
        }
    }

    /// A Core asset lock to an identity locks Platform's minimum top-up fee on top of the amount, and Platform charges
    /// less, so the identity receives the rest.
    private static func platformFeeNote(for route: SendRoute) -> String? {
        switch route {
        case .coreToIdentity:
            return String(localized: "Any unused part of the Platform fee goes to the identity.",
                                     comment: "Send › Confirm sheet: note under the amount of a payment to an identity: the part of the Platform fee that is not used is credited to the identity. Platform = Dash Platform.")
        // A Core asset lock to a Platform address pays the amount exactly; the unused reserve returns to one of this
        // wallet's own Platform addresses.
        case .coreToCore, .coreToShielded, .coreToPlatform, .shieldedToCore, .shieldedToShielded, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity, .shieldedToContact, .identityShieldedToContact:
            return nil
        }
    }

    /// The pair's warnings, then the DashPay reserve, then the link's or request's note and the addresses a request
    /// pays, then where the unused Platform fee goes, then the top-up note of the Current identity.
    private func makeWarnings(reserveCheck: AmountCheck?) -> [Warning] {
        let source = request.route.source
        var items = SendPairPolicy.warnings(source: source, destination: request.destination, isMax: request.isMax)
            .map { Self.content(of: $0, destination: request.destination.type) }
        if reserveCheck == .okWithReserveWarning {
            items.append(Self.line(.caution, SendAmountViewModel.reserveWarningText))
        }
        if let recipientCaution {
            items.append(Self.content(of: recipientCaution, destination: request.destination.type))
        }
        // A contact's note is Send's privacy line; Confirm says it as its own warning.
        if !request.isContactPayment, let note = SendAmountViewModel.note(of: request.destination) {
            items.append(Self.line(.info, note))
        }
        if let recipients = request.destination.verifiedRequest?.recipientsNotice {
            items.append(Self.line(.info, recipients))
        }
        if let platformFeeNote = Self.platformFeeNote(for: request.route) {
            items.append(Self.line(.info, platformFeeNote))
        }
        if recipient != nil, let notice = SendAmountViewModel.recipientNotice(isOwnIdentity: request.isOwnIdentityDestination) {
            items.append(Self.line(.info, notice))
        }
        return items.enumerated().map { Warning(id: $0, style: $1.style, title: $1.title, subtitle: $1.subtitle) }
    }

    /// The amount against the Identity balance as it is now, with the DashPay reserve; nil for another source or when
    /// the balance cannot be read.
    private func identityReserveCheck(fee: UInt64) async -> AmountCheck? {
        guard isIdentitySource, let credits = await balances.spendableBalance(of: .identity) else { return nil }
        return AmountRules.check(amount: request.amount * PlatformPaymentIdentityFundingPolicy.creditsPerDuff,
                                 source: .identity, balance: credits, fee: fee)
    }

    private static func content(of warning: ConfirmWarning, destination: Destination.Kind) -> Warning {
        switch warning {
        case .shieldedMadePublic where destination == .coreAddress:
            return line(.publicExposure, String(
                localized: "When sending from Shielded balance to Core the amount and destination becomes public",
                comment: "Send › Confirm sheet: warning that a payment from the private Shielded balance to Core makes the amount and the destination public."))
        case .shieldedMadePublic:
            // swiftlint:disable line_length
            return line(.publicExposure, String(
                localized: "Sending from Shielded to an address that is not Shielded makes the amount and the destination public.", comment: "Send › Confirm sheet: warning that a payment from the private Shielded balance to a non-Shielded address makes the amount and the destination public."))
            // swiftlint:enable line_length
        case .shieldedNotInstant:
            return line(.info, String(
                localized: "When sending from Shielded balance, the transaction is not instant and takes some time",
                comment: "Send › Confirm sheet: warning that a payment from the private Shielded balance is not instant and takes some time."))
        case .wrongAddressReminder:
            return line(.info, SendWarningText.doubleCheckTitle, SendWarningText.doubleCheckBody)
        case .processingTime:
            return line(.delay, SendWarningText.processingTimeTitle, SendWarningText.platformWithdrawalBody)
        case .emptyingCoreBalance:
            return line(.info, SendWarningText.coreDrainTitle, SendWarningText.coreDrainBody)
        case .contactWontSeePayer:
            return line(.info, String(localized: "\(recipientName(of: destination)) won't see who sent the payment", comment: "Send › Confirm sheet, private payment to a username: note that the payment is private, the recipient does not learn the sender. %@ = the recipient's name."))
        case .contactNewOwner:
            // swiftlint:disable line_length
            return line(.caution, String(
                localized: "This username now belongs to a different person than the one you tried to pay before. Check History before you send.",
                comment: "Send › Confirm sheet, private payment to a username: caution, the username belongs to another person than the one the user paid or tried to pay before (the payment may not have gone through)."))
        case .contactMayHaveBeenPaid:
            return line(.caution, String(
                localized: "An earlier payment to this person may have gone through. Check History before you send.",
                comment: "Send › Confirm sheet, private payment to a username: caution, an earlier payment may have been paid and the wallet cannot tell."))
            // swiftlint:enable line_length
        case .contactAddressChanged:
            return line(.caution, String(
                // swiftlint:disable:next line_length
                localized: "\(recipientName(of: destination))'s address changed since you last tried to pay them. Check with them and check History before you send.",
                // swiftlint:disable:next line_length
                comment: "Send › Confirm sheet, private payment to a username: caution, the recipient's shielded address changed since the last payment or payment attempt to them (it may not have gone through). %@ = the recipient's name."))
        }
    }

    /// The recipient's name in a contact payment's warnings, which only a username destination has.
    private static func recipientName(of destination: Destination.Kind) -> String {
        if case .dashPayContact(let target) = destination { return target.name }
        return ""
    }

    /// A warning line whose id `makeWarnings` sets once the list is complete.
    private static func line(_ style: Warning.Style, _ title: String, _ subtitle: String? = nil) -> Warning {
        Warning(id: 0, style: style, title: title, subtitle: subtitle)
    }
}
