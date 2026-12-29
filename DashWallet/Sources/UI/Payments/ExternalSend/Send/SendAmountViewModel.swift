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
import DashUIKit
import Foundation
import SwiftDashSDK
import UIKit

/// What Continue hands to the flow: the pair, the destination, the DASH amount in duffs and whether the amount
/// is the planned Max.
struct SendAmountRequest: Equatable {
    let route: SendRoute
    let destination: Destination
    let amount: UInt64
    let isMax: Bool
    /// The exact credits of the Shielded sweep plan when the amount is its Max, nil otherwise. `amount` is those
    /// credits rounded down to duffs; the coordinator checks the sweep against the credits. A contact route does not
    /// use it: Continue plans the contact's sweep again (`.sweepAll`).
    let sweepCredits: UInt64?
    /// The destination is the holder's own Current identity, as Send decided the route from it: Confirm's name and
    /// top-up notice read this same fact (`recipientName(for:isOwn:)`, `recipientNotice(isOwnIdentity:)`).
    let isOwnIdentityDestination: Bool
    /// The wallet the Current identity was read for, when the destination is that identity; nil otherwise or when
    /// the read named no wallet.
    let ownIdentityWalletId: Data?
    /// Whether Send's read knew the Current identity (`SendPairFacts.isIdentityKnown`).
    let isIdentityKnown: Bool

    init(route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64? = nil,
         isOwnIdentityDestination: Bool, ownIdentityWalletId: Data? = nil, isIdentityKnown: Bool = true) {
        self.isIdentityKnown = isIdentityKnown
        self.route = route
        self.destination = destination
        self.amount = amount
        self.isMax = isMax
        self.sweepCredits = sweepCredits
        self.isOwnIdentityDestination = isOwnIdentityDestination
        self.ownIdentityWalletId = isOwnIdentityDestination ? ownIdentityWalletId : nil
    }

    /// A shielded payment to a DashPay contact.
    var isContactPayment: Bool {
        if case .dashPayContact = destination.type { return true }
        return false
    }

    /// Whose the destination is for History's row of the send, on the read Confirm shows: an Identity ID is the
    /// wallet's own when it is the Current identity (with the wallet it was read for), someone else's otherwise;
    /// every other destination is left to the ledger.
    var destinationOwner: CreditSendDestinationOwner {
        switch destination.type {
        case .identityID:
            // A Core top-up on a read that did not know the Current identity names no owner, and Continue refuses it.
            // The other routes to an identity keep their reading (dashwallet-ios#1860).
            if route == .coreToIdentity, !isIdentityKnown { return .unknownToSite }
            guard isOwnIdentityDestination else { return .someoneElse }
            return ownIdentityWalletId.map { .spendingWallet($0) } ?? .unknownToSite
        case .coreAddress, .shieldedAddress, .platformAddress, .paymentRequest, .dashPayContact:
            return .unknownToSite
        }
    }
}

/// DASH and local currency, as the Send screen and Select source show them. Every answer is nil without a rate.
protocol SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal?
    /// Duffs for a local-currency amount, rounded down.
    func duffs(forFiat fiat: Decimal) -> UInt64?
    /// The local-currency value of `duffs`, formatted for display.
    func fiatText(forDuffs duffs: UInt64) -> String?
    /// The local-currency value of `credits`, every credit converted, formatted as `fiatText(forDuffs:)`.
    func fiatText(forCredits credits: UInt64) -> String?
}

/// The app's rate (`CurrencyExchanger`) in the app's local currency (`App.fiatCurrency`).
struct LiveSendAmountConverter: SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal? {
        try? CurrencyExchanger.shared.convertDash(amount: duffs.dashAmount, to: App.fiatCurrency)
    }

    func duffs(forFiat fiat: Decimal) -> UInt64? {
        guard let dash = try? CurrencyExchanger.shared.convertToDash(amount: fiat, currency: App.fiatCurrency) else {
            return nil
        }
        return SendAmountViewModel.duffs(of: dash)
    }

    func fiatText(forDuffs duffs: UInt64) -> String? {
        fiat(forDuffs: duffs)?.formattedFiatAmount
    }

    /// As the Identity Shielded review converts its plan's credits (`PlatformCreditsFormatter.dashDecimal`).
    func fiatText(forCredits credits: UInt64) -> String? {
        let dash = PlatformCreditsFormatter.dashDecimal(credits)
        return (try? CurrencyExchanger.shared.convertDash(amount: dash, to: App.fiatCurrency))?.formattedFiatAmount
    }
}

/// Feature 1's planner over the paying account of a contact route: its outcome for an amount, in feature 1's terms
/// (AC-06, AC-08); nil when the account is not known, the route is not a contact's, the check was cancelled or the
/// planner gave no result.
@MainActor
protocol ContactSourcePlanChecking {
    func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome?
    /// The paying account's spendable credits (notes a pending spend holds excluded); nil when they cannot be read.
    func spendableCredits(route: SendRoute) async -> UInt64?
    /// Why the SDK cannot plan the paying account's sweep, in the contact's terms, when no retry can help:
    /// `.notActiveOnNetwork` when the payment is not active on the connected network (AC-17); nil otherwise.
    func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal?
}

extension ContactSourcePlanChecking {
    /// Feature 1's refusal of the amount from the paying account; nil when the plan fits or could not be made.
    func refusal(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> String? {
        await outcome(route: route, amount: amount)?.refusalMessage
    }

    /// What a Max leaves on the paying account (AC-06): feature 1's judgement on a sweep planned now, used only when
    /// that sweep spent the payment plan's `sentInput` and found something staying; otherwise (feature 1's «nothing
    /// stays», another input, no judgement) the spendable credits decide: above what the plan spends, the rest as
    /// not judged; equal, nothing stays; nil when they cannot be read, or are fewer than the plan spent.
    func stays(route: SendRoute, sentInput: UInt64) async -> IdentityShieldedStays? {
        if case .fits(let plan, _, _, _, let stays) = await outcome(route: route, amount: .sweepAll),
           plan.totalInput == sentInput, stays != IdentityShieldedStays.none {
            return stays
        }
        // «Nothing stays» is said only against the payment's own plan: the credits equal to what it spends.
        guard let credits = await spendableCredits(route: route) else {
            DWLogger.log("Contact payment stays: credits not read")
            return nil
        }
        if credits == sentInput { return IdentityShieldedStays.none }
        // Fewer credits than the plan spent: the snapshot moved since the plan, so what stays is not known.
        guard credits > sentInput else {
            DWLogger.log("Contact payment stays: credits below the plan's input")
            return nil
        }
        return .notJudged(credits - sentInput)
    }
}

/// Feature 1's planner over Shielded (account 0) or the active identity's account.
@MainActor
struct LiveContactSourcePlanChecks: ContactSourcePlanChecking {
    // Not the synthesized one: a default argument outside the main actor creates it.
    // swiftlint:disable:next unneeded_synthesized_initializer
    nonisolated init() {}

    func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
        // No line here: Send asks with every amount, and Continue logs its own refusal.
        guard let account = Self.account(of: route) else { return nil }
        let planner = IdentityShieldedTransferPlanner.live()
        let request = planner.request(account: account, amount: amount)
        // A check a newer amount overtook stops its planner instead of running on.
        await withTaskCancellationHandler { await request.value } onCancel: { request.cancel() }
        guard !Task.isCancelled, case .result(let outcome) = planner.state else { return nil }
        return outcome
    }

    func spendableCredits(route: SendRoute) async -> UInt64? {
        // No line here: `stays` logs the credits not read.
        guard let account = Self.account(of: route) else { return nil }
        return await IdentityShieldedTransferPlanner.liveSpendable(account)
    }

    func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? {
        // The SDK's plan does not stop when a newer amount overtakes the check: its answer is then not logged.
        do {
            _ = try await LiveShieldedSpendPlanner().plan(route: route, amount: .sweepAll, toCoreAddress: nil)
            if !Task.isCancelled { DWLogger.log("Contact payment Max check: planned, no refusal") }
            return nil
        } catch let error as PlatformWalletError {
            if case .notSent(.notActiveOnNetwork) = ContactPaymentOutcome.map(error) {
                if !Task.isCancelled { DWLogger.log("Contact payment Max check: refused notActiveOnNetwork") }
                return .notActiveOnNetwork
            }
            if !Task.isCancelled {
                DWLogger.log("Contact payment Max check: no refusal, \(AppLogMessage.errorSummary(error))")
            }
            return nil
        } catch {
            if !Task.isCancelled {
                DWLogger.log("Contact payment Max check: no refusal, \(AppLogMessage.errorSummary(error))")
            }
            return nil
        }
    }

    /// The paying account of a contact route: Shielded's (0) or the active identity's; nil for another route or an
    /// identity account not bound yet.
    private static func account(of route: SendRoute) -> UInt32? {
        switch route {
        case .shieldedToContact:
            return 0
        case .identityShieldedToContact:
            return PlatformAddressSyncCoordinator.shared.identityShielded.accountIndex
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }
}

/// A shielded source's balance turning readable (`isReadable`) or not, as Send follows it (SCR-04 «source not read»).
struct SourceReadability: Equatable {
    let source: SendSource
    let isReadable: Bool
}

/// What the holder did on Send that keeps the source on screen (`SendAmountViewModel.lockSource`, MO-1239 AC-1):
/// any action on Send, and any sheet over it.
enum SourceTouch: Equatable, CaseIterable {
    case keypad
    case max
    /// The source picker opened, or a source was picked.
    case sourcePicker
    case continuing
    /// A sheet opened over Send (Confirm, Send failed, the held lock).
    case sheetOnTop
    /// Try again, under the amount or in the fee-failure dialog.
    case tryAgain
    /// The fee-failure dialog's Close.
    case feeDialogClosed
    /// The DASH / local currency switch.
    case unitToggle
    case payViaCore

    /// The touch as the log names it.
    var logName: String {
        switch self {
        case .keypad: "keypad input"
        case .max: "Max"
        case .sourcePicker: "the source picker"
        case .continuing: "Continue"
        case .sheetOnTop: "a sheet over Send"
        case .tryAgain: "Try again"
        case .feeDialogClosed: "closing the fee dialog"
        case .unitToggle: "the unit switch"
        case .payViaCore: "Pay via Core"
        }
    }
}

/// An action the holder takes on Send's own screen (`SendAmountViewModel.perform`).
enum SendUserAction: Equatable {
    case keypad(String)
    case max
    case continuing
    case unit(InternalTransferUnit)
    case tryAgain
    case closeFeeDialog
    case payViaCore

    /// How the action touches Send: every one locks its source.
    var touch: SourceTouch {
        switch self {
        case .keypad: .keypad
        case .max: .max
        case .continuing: .continuing
        case .unit: .unitToggle
        case .tryAgain: .tryAgain
        case .closeFeeDialog: .feeDialogClosed
        case .payViaCore: .payViaCore
        }
    }
}

/// SCR-04 Send: the source, the amount in DASH or local currency, Max and the fee estimate for the pair.
/// The amount is always held in duffs; the typed text is only how it is shown.
@MainActor
final class SendAmountViewModel: ObservableObject {
    enum State: Equatable {
        case amountEmpty
        case estimating
        case feeFailed
        /// The amount is above the balance less the fee or more than the route's funding step can pay, or the source
        /// holds nothing.
        case notEnough
        /// Below the smallest amount the send path takes on the route (`minimumDuffs`, `ExternalSendExecutor
        /// .routeMinimum`): a Core output's, a Core top-up's, Platform's minimum output to a Platform address, an
        /// identity top-up's or credit transfer's, or Platform's minimum withdrawal to Core.
        case belowMinimum
        /// Platform to Core: the SDK refused this amount (`SourceFacts.Funding.refusedBySDK`); its reason or range is
        /// the message, and Try again asks it again, as a refusal can be temporary.
        case withdrawalRefused
        /// Max found no amount on the other routes: `maxNotice` says why (an earlier payment still pending, a balance
        /// too low for the fee), and Try again plans it again. Not sent until a plan lands or the amount is edited.
        case maxUnavailable
        /// Identity Shielded's balance, or a contact payment's Shielded balance, is not read yet (syncing or
        /// unknown), or the source is held after a transfer on any route: nothing can be paid until it is read, and
        /// it is not a failure to show. It is read again once it can be.
        case sourceNotRead
        /// Continue could not confirm whose the identity is (`ExternalSendError.identityUnverified`): Send says so,
        /// with Try again, which reads the Current identity again. Continue stays off until then or a source pick.
        case identityUnverified
        case ready
    }

    /// What Send knows about the source; `state` and Continue derive from it.
    @Published private(set) var facts = SourceFacts(source: .core, route: nil) {
        didSet {
            syncFeeFailureDialog()
            // The identity line belongs to Core to Identity, whose owner Continue checks: any other route drops it,
            // and a return to Core to Identity starts from the read Send has then.
            if facts.route != .coreToIdentity { isIdentityUnverified = false }
        }
    }
    @Published private(set) var unit: InternalTransferUnit = .dash
    @Published private(set) var amountText = ""
    /// The one decimal separator of the amount text: the keypad's (`NumberKeyboardButton` types the current locale's),
    /// so a filled amount and a typed one read the same and the keypad sees the separator it typed.
    private let decimalSeparator: String
    @Published private(set) var amountDuffs: UInt64 = 0 {
        didSet { syncFeeFailureDialog() }
    }
    /// The fee-failure dialog is open. It opens once per failure streak: the first `.feeFailed` after an answered
    /// estimate opens it, and no later failure reopens it until an estimate is answered again.
    @Published private(set) var isFeeFailureDialogPresented = false
    /// The dialog already opened for the current failure streak.
    private var isFeeFailureStreakReported = false
    /// The note that says why the source was changed, until the holder picks a source.
    @Published private(set) var sourceChangedNotice: String?
    /// Why a Max tap filled no amount (`SendMaxPlanResult.unavailable`, or a Max of 0), shown in every state but the
    /// fee failure, which wins. It stays through the tap's own check of the amount on screen, and goes with the
    /// amount, the source, the next Max, or the next answer about the amount after a later source read or a
    /// preparation failure (Try again, Confirm's refusal, a re-ask after preparation, the end of a restore sync), on
    /// every route.
    @Published private(set) var maxNotice: String? {
        didSet { maxNoticeEndsWithNextAnswer = false }
    }
    /// What the old Send says next to the planned Max on screen (`SendMaxPlan.notice`); shown only while that Max is
    /// ready, so it never hides a failure or a refusal.
    @Published private(set) var maxPlanNotice: String?
    /// A source read started after the Max line was set: the next answer about the amount replaces the line.
    private var maxNoticeEndsWithNextAnswer = false
    /// How long typing must pause before the SDK is asked about a Platform to Core amount. Tests set it to zero.
    var typingDebounce: Duration = .milliseconds(400)
    /// The last Platform to Core SDK call (an amount preflight or the Max lookup), finished or not: it outlives a
    /// cancelled operation, and the next call waits for it to end.
    private var sdkCall: Task<Void, Never>?
    /// SDK calls waiting for the one before them to end.
    private(set) var queuedSDKCalls = 0
    /// Preparation at Continue failed for this typed Platform to Core amount: Send keeps the fee failure with Try
    /// again even when the SDK accepts the amount on its own re-ask, so the holder is not sent back to a ready screen
    /// with no word. Ends with Try again, an edit, a source pick, or a Max tap (offered while the SDK refuses).
    private var preparationFailed = false
    /// Continue's handler is still running (it prepares the send).
    @Published private var isContinuing = false
    /// A restored wallet's first sync is still running (`WalletSendService.isBlockedByInitialRestoreSync`).
    /// The source balance is read again when it ends: funds the sync restored count without a new pick.
    @Published private var isInitialRestoreSyncRunning = false {
        didSet {
            guard oldValue, !isInitialRestoreSyncRunning else { return }
            rereadWhenSyncEnds()
        }
    }
    /// A sync ended while Continue prepared.
    private var rereadsWhenContinueEnds = false
    private var initialRestoreSyncCancellable: AnyCancellable?
    private var sourceReadableCancellable: AnyCancellable?
    private let initialRestoreSyncNow: () -> Bool
    /// The chain is synced (`SyncingActivityMonitor` `.syncDone`), which the Core to Shielded drain needs
    /// (`ShieldedTransferCoordinator.performWalletDrain`). It leaves `.syncDone` on every new block, so it turns false
    /// and back on a synced wallet too. A drain Max waiting for it (`SourceFacts.awaitsSync`) is planned when it turns
    /// true, and one Max lands per sync (a later gate's reread restarts a plan in flight); a Max planned while synced,
    /// or a plan running while synced, is planned again by no flicker.
    @Published private var isChainSynced = false {
        didSet {
            guard !oldValue, isChainSynced, !isClosed, facts.awaitsSync, facts.max != nil else { return }
            rereadWhenSyncEnds()
        }
    }
    private var chainSyncCancellable: AnyCancellable?
    /// A reread for an ended sync is started and has not begun yet: a second gate ending with it starts none.
    private var isSyncRereadPending = false

    /// Called with what Continue hands on; only when `isContinueEnabled`. Continue shows busy until it returns.
    var onContinue: ((SendAmountRequest) async -> Void)?

    private let destination: Destination
    private let pinnedSource: SendSource?
    private let recipient: IdentityRecipient?
    private let balances: ExternalSendBalanceReading
    private let feeEstimator: SendFeeEstimating
    private let maxPlanner: SendMaxPlanning
    private let converter: SendAmountConverting
    private let currentIdentity: CurrentIdentityReading
    /// The smallest transfer fee in credits (`estimateShieldedFee(.transfer, 2)`), for a contact payment.
    private let contactSmallestFee: @MainActor () -> UInt64?
    private let contactPlanChecks: ContactSourcePlanChecking
    /// The smallest transfer fee of a contact payment, read once for the screen (`readContactFee`); nil when it could
    /// not be read (OD-38), or before the first read of a source.
    private var contactFeeCredits: UInt64?
    /// Feature 1's refusal of the amount from the contact payment's source, Shielded or Identity Shielded (AC-08):
    /// set by every contact check of an amount, cleared when the source is read again.
    @Published private var contactPlanRefusal: String?
    /// Continue's refusal for a contact: when Continue can help, shown until a new amount, a planned Max, a source,
    /// the next Continue or a return to Send; for the rest of this screen when it cannot.
    @Published private var contactContinueRefusal: ContactPrepareRefusal? {
        didSet { updatePayViaCore() }
    }
    /// «Pay via Core» is offered under the refusal: only on Continue's «has not published», and only while the
    /// contact's Core payment channel works, read when the refusal is set and again on every contact list change
    /// (pay-contact-from-profile AC-06).
    @Published private(set) var isPayViaCoreVisible = false
    /// Called with the DASH amount Send shows (nil after Max or with an empty field) when the payer taps «Pay via
    /// Core»; only while `isPayViaCoreVisible`.
    var onPayViaCore: ((UInt64?) -> Void)?
    private let contacts: EstablishedContactChecking
    private var contactsChangedCancellable: AnyCancellable?
    private let log: (String) -> Void
    /// Send's own reason why a contact's Max has no plan, before any Continue (`.notActiveOnNetwork`, AC-17): set by a
    /// contact check of a Max with no plan, cleared by the next check that answers and when the source is read again.
    /// Read only through `sendMaxRefusal`.
    @Published private var contactMaxRefusal: ContactPrepareRefusal?
    /// Send's own Max reason, while the amount is still the Max with no plan it was given for: a typed amount, or a
    /// Max planned, drops it at once, before that amount's checks answer (AC-17).
    private var sendMaxRefusal: ContactPrepareRefusal? { facts.max == .unplanned ? contactMaxRefusal : nil }
    /// Send's read of the Current identity; not known until `load` reads it. Written only through `adopt`.
    private var pairFacts = SendPairFacts(read: .unknown)
    /// Source picks taken so far: a Try again's identity read that a pick overtook is dropped (`retryFee`).
    private var pickCount = 0
    /// Continue's last answer was that whose the identity is could not be confirmed (`confirmReportedIdentityUnverified`).
    @Published private var isIdentityUnverified = false
    /// `load` has run: the screen's `.task` runs again whenever the view reappears, and that must not reset a picked
    /// source or a typed amount.
    private var didLoad = false
    /// `load` has applied the starting source, or a pick overtook it.
    private var isStartingSourceSettled = false
    /// A contact's Send started on Shielded only because Identity Shielded's balance, the transfer fee or the Current
    /// identity was not read yet: the first real read may still move it to Identity Shielded, once
    /// (`switchToIdentityShieldedIfDue`, MO-1239 AC-1). Ends with that read's answer, either way, or the first touch.
    private var awaitsContactSourceRead = false
    /// The holder's first touch of Send (`lockSource`); nil while untouched. From then on the source on screen changes
    /// only by a pick.
    private var sourceLock: SourceTouch?
    /// Posts a VoiceOver announcement.
    private let announce: (String) -> Void
    /// The wait's Current identity is known (at load, or by the wait's first known read): a switch needs the same
    /// identity of the same wallet. Not known yet, the wait ends when the runtime, the wallet or the network changes.
    private var contactSourceIdentityKnownAtWait = false
    /// The active-wallet generation (`SwiftDashSDKWalletRuntime.activeWalletGeneration`) when Send opened, and its
    /// reader: a wallet, network or store change since then ends the wait, whenever its notification lands.
    private let openedWalletGeneration: UInt64
    private let walletGeneration: @MainActor () -> UInt64
    private var contactSourceInputsCancellable: AnyCancellable?
    private var contactSourceScopeCancellable: AnyCancellable?
    /// A sync ended before the starting source was settled.
    private var rereadsWhenStartingSourceSettles = false
    /// Sources that turned readable when Send could not answer at once: while a read ran, before the starting source
    /// was settled, or while another source was on screen. Each is kept until Send answers it: when that source is
    /// on screen and not read, after a read of it ends, after `load`, or once Send marks it held.
    private var readableDuringRead: Set<SendSource> = []
    /// The source operation running: the read of a source's balance and what follows it. A newer source operation
    /// cancels it, and a cancelled one changes nothing.
    private var sourceTask: Task<Void, Never>?
    /// The source read's one read of the route's funding limit (`SendMaxPlanning.fundingLimit`): every check of an
    /// amount and the Max plan on that source use it, until the next source read.
    private var fundingLimitRead: Task<SendFundingLimit, Never>?
    /// The amount operation running: an estimate or a Max plan. A newer one or a source operation cancels it, and a
    /// cancelled one changes nothing.
    private var amountTask: Task<Void, Never>?

    init(destination: Destination, pinnedSource: SendSource?, recipient: IdentityRecipient? = nil,
         balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
         feeEstimator: SendFeeEstimating = ExternalSendFeeEstimator(),
         maxPlanner: SendMaxPlanning = LiveSendMaxPlanner(),
         converter: SendAmountConverting = LiveSendAmountConverter(),
         currentIdentity: CurrentIdentityReading = WalletCurrentIdentityReader(),
         initialRestoreSync: AnyPublisher<Bool, Never> = WalletSendService.coreSpendBlockedByInitialRestoreSync,
         initialRestoreSyncNow: @escaping () -> Bool = { WalletSendService.isCoreSpendBlockedByInitialRestoreSync },
         chainSynced: AnyPublisher<Bool, Never> = SendAmountViewModel.chainSynced,
         decimalSeparator: String = Locale.current.decimalSeparator ?? ".",
         contactSmallestFee: @escaping @MainActor () -> UInt64? = { IdentityShieldedTransferPlanner.liveSmallestFee() },
         contactPlanChecks: ContactSourcePlanChecking = LiveContactSourcePlanChecks(),
         sourceReadability: AnyPublisher<SourceReadability, Never>? = nil,
         contacts: EstablishedContactChecking = LiveEstablishedContacts(),
         contactsChanged: AnyPublisher<Void, Never>? = nil,
         log: @escaping (String) -> Void = { DWLogger.log($0) },
         announce: @escaping (String) -> Void = { UIAccessibility.post(notification: .announcement, argument: $0) },
         contactSourceInputsChanged: AnyPublisher<Void, Never>? = nil,
         contactSourceScopeEnded: AnyPublisher<String, Never>? = nil,
         walletGeneration: @escaping @MainActor () -> UInt64 = { SwiftDashSDKWalletRuntime.activeWalletGeneration }) {
        self.destination = destination
        self.walletGeneration = walletGeneration
        openedWalletGeneration = walletGeneration()
        self.announce = announce
        self.contacts = contacts
        self.log = log
        self.contactSmallestFee = contactSmallestFee
        self.contactPlanChecks = contactPlanChecks
        self.decimalSeparator = decimalSeparator
        self.pinnedSource = pinnedSource
        self.recipient = destination.type == .identityID ? recipient : nil
        self.balances = balances
        self.feeEstimator = feeEstimator
        self.maxPlanner = maxPlanner
        self.converter = converter
        self.currentIdentity = currentIdentity
        self.initialRestoreSyncNow = initialRestoreSyncNow
        initialRestoreSyncCancellable = initialRestoreSync
            .sink { [weak self] in self?.isInitialRestoreSyncRunning = $0 }
        chainSyncCancellable = chainSynced.sink { [weak self] in self?.isChainSynced = $0 }
        // nil: the live coordinator's, read here on the main actor.
        sourceReadableCancellable = (sourceReadability ?? Self.liveSourceReadability)
            .sink { [weak self] change in
                if change.isReadable {
                    self?.sourceBecameReadable(change.source)
                } else {
                    self?.sourceBecameUnreadable(change.source)
                }
            }
        contactsChangedCancellable = (contactsChanged ?? Self.liveContactsChanged)
            .sink { [weak self] in self?.updatePayViaCore() }
        contactSourceInputsCancellable = (contactSourceInputsChanged ?? Self.liveContactSourceInputsChanged)
            .sink { [weak self] in
                guard let self, awaitsContactSourceRead else { return }
                Task { await self.switchToIdentityShieldedIfDue() }
            }
        contactSourceScopeCancellable = (contactSourceScopeEnded ?? Self.liveContactSourceScopeEnded)
            .sink { [weak self] reason in
                guard let self, awaitsContactSourceRead, !contactSourceIdentityKnownAtWait else { return }
                endContactSourceWait("stays on shielded, \(reason) before the Current identity was read")
            }
    }

    /// The transfer fee and the Current identity may have turned readable: the runtime started (its manager estimates
    /// the fee, its wallet names the identity), or the identity's snapshot changed (`DWCurrentUserIdentityInfo`
    /// rebuilds it on the registration bridge's change too).
    private static var liveContactSourceInputsChanged: AnyPublisher<Void, Never> {
        Publishers.Merge3(
            NotificationCenter.default.publisher(for: SwiftDashSDKHost.runtimeDidStartNotification),
            NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated),
            NotificationCenter.default.publisher(for: DWIdentityRegistrationBridge.stateChangedNotification))
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// The runtime, the wallet or the network changed: an identity read after it is not the one Send opened for.
    private static var liveContactSourceScopeEnded: AnyPublisher<String, Never> {
        Publishers.Merge3(
            NotificationCenter.default.publisher(for: SwiftDashSDKHost.runtimeDidStopNotification)
                .map { _ in "the runtime stopped" },
            NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
                .map { _ in "the wallet changed" },
            NotificationCenter.default.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange)
                .map { _ in "the network changed" })
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private static var liveContactsChanged: AnyPublisher<Void, Never> {
        NotificationCenter.default.publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification)
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func updatePayViaCore() {
        let isVisible = Self.offersPayViaCore(on: contactContinueRefusal) && isContactCoreChannelWorking
        if isPayViaCoreVisible != isVisible { isPayViaCoreVisible = isVisible }
    }

    /// The one refusal «Pay via Core» is offered on (AC-06): every other leaves the payer where feature 4 does.
    private static func offersPayViaCore(on refusal: ContactPrepareRefusal?) -> Bool {
        switch refusal {
        case .notPublished: return true
        case .notEstablished, .couldNotBeChecked, .usernameMoved, .nameGone, .earlierPaymentMayArrive,
             .notActiveOnNetwork, .belowPlanFee, .balance, nil:
            return false
        }
    }

    /// The contact is still held as established and its Core payment channel works, so its Core payment can open.
    private var isContactCoreChannelWorking: Bool {
        guard case .dashPayContact(let target) = destination.type,
              let contact = contacts.contact(contactIdentityId: target.identityId) else { return false }
        return !contact.paymentChannelBroken
    }

    /// The payer's «Pay via Core»: hands on the DASH amount Send shows, none after Max, so Core works out its own, and
    /// none while the field is empty (a contact's Max that found no plan clears it).
    func payViaCore() {
        lockSource(.payViaCore)
        guard isPayViaCoreVisible else { return }
        let carried = isMaxAmount ? "Max, no amount" : amountDuffs == 0 ? "empty field, no amount" : "amount"
        let duffs: UInt64? = isMaxAmount || amountDuffs == 0 ? nil : amountDuffs
        log("Contact payment Send: Pay via Core tapped, \(carried) carried")
        onPayViaCore?(duffs)
    }

    /// Whether the chain is synced (`SyncingActivityMonitor` `.syncDone`) now, then after every sync state change.
    nonisolated static var chainSynced: AnyPublisher<Bool, Never> {
        NotificationCenter.default.publisher(for: SyncingActivityMonitor.syncStateChangedNotificationName)
            .receive(on: DispatchQueue.main)
            .map { _ in () }
            .prepend(())
            .map { _ in SyncingActivityMonitor.shared.state == .syncDone }
            .eraseToAnyPublisher()
    }

    /// A balance Send could not read became readable: the source on screen is read again, its amount kept (SCR-04
    /// «source not read»). The event comes once per turn, so one Send cannot answer now (a read runs, the starting
    /// source is not settled, the event is another source's, or the source is not «not read») is kept until Send
    /// answers it (`rereadIfReadableMeanwhile`).
    private func sourceBecameReadable(_ readable: SendSource) {
        guard didLoad else { return }
        if readable == .identityShielded, awaitsContactSourceRead {
            Task { await self.switchToIdentityShieldedIfDue() }
        }
        guard isStartingSourceSettled, readable == source, state == .sourceNotRead else {
            readableDuringRead.insert(readable)
            return
        }
        Task { await self.rereadSource() }
    }

    /// A balance Send read stopped being readable while Send is open (a hold began, or the store no longer has a
    /// balance): the source on screen is read again, which cancels its amount work and, read held or unknown, shows
    /// it not read with nothing to continue (SCR-04 «source not read»); its readable event reads it again and plans
    /// again. A readable event kept for the source no longer holds. A read Send cannot start now waits as a sync's
    /// does (`rereadWhenSyncEnds`).
    private func sourceBecameUnreadable(_ unreadable: SendSource) {
        readableDuringRead.remove(unreadable)
        guard didLoad, unreadable == source, state != .sourceNotRead else { return }
        DWLogger.log("External send: \(unreadable) became unreadable while Send is open, read again")
        rereadWhenSyncEnds()
    }

    /// Answers a kept readable event of the source on screen when it is not read: after a read ended (`readSource`
    /// when its read was current, `load` whether or not a pick overtook it), and once Send marks it held
    /// (`isSourceHeldNow`). The source is read again. An event is used up only when it is answered: while the source
    /// reads, or reads as readable, it stays; another source's event stays for when that source is on screen.
    private func rereadIfReadableMeanwhile() {
        guard isStartingSourceSettled, facts.balance != .loading, state == .sourceNotRead,
              readableDuringRead.remove(source) != nil else { return }
        Task { await self.rereadSource() }
    }

    // MARK: - What the screen shows

    var destinationTypeText: String {
        switch destination.type {
        case .coreAddress: return String(localized: "Core address", comment: "Send › Enter amount: caption of the destination, a Dash address on the main Dash chain (Core). Noun.")
        case .shieldedAddress: return String(localized: "Shielded address", comment: "Send › Enter amount: caption of the destination, a private Shielded Dash address. Noun.")
        case .platformAddress: return String(localized: "Platform address", comment: "Send › Enter amount: caption of the destination, an address on Dash Platform. Noun.")
        case .identityID: return String(localized: "Identity", comment: "Send › Enter amount: caption of the destination, an identity, an account on Dash Platform. Noun.")
        case .paymentRequest: return String(localized: "Payment request", comment: "Send › Enter amount: caption of the destination, a payment request opened from a link or scan. Noun.")
        case .dashPayContact: return String(localized: "Contact", comment: "Send › Enter amount: caption of the destination, one of the user's DashPay contacts, paid by username. Noun.")
        }
    }

    /// The address with its first six and last five characters; a payment request names its host.
    var shortAddress: String { Self.shortAddress(of: destination) }
    /// The To card's line under its title: a contact's username, so the name and the username each get the
    /// card's width (SCR-04); nil for every other destination.
    var toCardSubtitle: String? {
        if case .dashPayContact = destination.type { return shortAddress }
        return nil
    }
    /// The To card's trailing text: the short address, or nil for a contact, whose username is the subtitle.
    var toCardTrailingText: String? {
        if case .dashPayContact = destination.type { return nil }
        return shortAddress
    }
    /// A link's label or a payment request's merchant; nil when there is none.
    var destinationLabel: String? { Self.label(of: destination) }
    /// A link's message or a payment request's memo; nil when there is none.
    var destinationNote: String? { Self.note(of: destination) }

    var destinationIcon: DashUIKit.DashIconSource {
        switch destination.type {
        case .coreAddress, .paymentRequest: return DashIcon.Menu.dashLogoSquare.source
        case .shieldedAddress: return DashIcon.Features.shield.source
        case .platformAddress: return DashIcon.Features.platform.source
        case .identityID: return DashIcon.Features.identity.source
        case .dashPayContact: return DashIcon.Features.shield.source
        }
    }

    var source: SendSource { facts.source }
    var route: SendRoute? { facts.route }
    /// The source's balance in duffs (an identity's credits already converted); nil while it is read or when it could
    /// not be read.
    var sourceBalanceDuffs: UInt64? {
        facts.knownBalance.map { source == .identity ? AmountRules.dashValue(of: $0) : $0 }
    }

    /// The fee estimate in the source's own unit (credits for an Identity); nil until known or when it failed.
    var fee: UInt64? { facts.knownFee }

    private var nativeBalance: UInt64? { facts.knownBalance }

    private var isMax: Bool {
        if case .planned = facts.max { return true }
        return false
    }

    /// The amount is a Max that a source or balance change plans again: planned, being planned again, or not planned
    /// on the last read. A Max tap whose plan has not landed is not one yet, and neither is an empty field whose Max
    /// found nothing: Try again and the end of the restore sync plan that one again (`rereadSource`), and a Max tap
    /// starts a new plan; another source does not plan it. A typed amount whose Max tap could not read anything is
    /// one (its Max was asked for and is not sent as typed).
    private var isMaxAmount: Bool {
        isMax || facts.max == .replanning || (facts.max == .unplanned && amountDuffs > 0)
    }

    var sourceTitle: String { source.title }

    var sourceBalanceText: String? { sourceBalanceDuffs?.formattedDashAmount }
    var sourceBalanceFiatText: String? { sourceBalanceDuffs.flatMap { converter.fiatText(forDuffs: $0) } }
    var fiatCurrencyCode: String { App.fiatCurrency }

    var isFiatAvailable: Bool { converter.fiat(forDuffs: 1) != nil }

    /// The amount in the other unit than the one typed: the local value of a DASH amount, or the DASH value of
    /// a local amount; nil while the amount is empty or without a rate.
    var secondaryAmountText: String? {
        guard amountDuffs > 0 else { return nil }
        switch unit {
        case .dash: return converter.fiatText(forDuffs: amountDuffs)
        case .fiat: return amountDuffs.formattedDashAmount
        }
    }

    /// The DASH side of the amount field, without a currency symbol.
    var dashAmountDisplay: String {
        switch unit {
        case .dash: return amountText
        case .fiat: return amountDuffs > 0 ? typed(amountDuffs.dashAmount, digits: 8) : ""
        }
    }

    /// The local-currency side of the amount field, without a currency symbol.
    var fiatAmountDisplay: String {
        switch unit {
        case .fiat: return amountText
        case .dash:
            guard amountDuffs > 0, let fiat = converter.fiat(forDuffs: amountDuffs) else { return "" }
            return typed(fiat, digits: 2)
        }
    }

    /// The To row's name for an Identity ID: "Your identity" or the username; nil falls back to the short ID. Whether
    /// it is the holder's own identity is Send's read, the one the route was decided by.
    var recipientName: String? {
        recipient.flatMap { Self.recipientName(for: $0, isOwn: isOwnIdentityDestination) }
    }

    /// The destination is the holder's own Current identity, on Send's read (`pairFacts`), the one the route was
    /// decided by.
    private var isOwnIdentityDestination: Bool {
        destination.type == .identityID && pairFacts.ownIdentityID == destination.text
    }

    private var identityMaxResult: AmountRules.MaxResult? {
        guard source == .identity, !isAmountLocked, let nativeBalance, let fee else { return nil }
        return AmountRules.identityMax(balanceCredits: nativeBalance, feeCredits: fee)
    }

    /// Next to Max on the Identity source: why Max is off (AC-09).
    var reserveNote: String? {
        guard case .disabledReserveSpent = identityMaxResult else { return nil }
        return Self.reserveSpentText
    }

    static let reserveSpentText = String(
        localized: "Everything above the DashPay reserve is already spent, so Max is off. You can still type an amount.",
        comment: "Send › Enter amount: notice that the Max button is off because everything above the DashPay reserve is already spent. Max = the largest possible amount.")
    static let balanceNotEnoughText = String(localized: "Balance not enough", comment: "Send › Enter amount: error under the amount: it is more than the balance of the chosen source.")

    /// An Identity amount that can be sent but leaves less than the DashPay reserve (AC-09).
    var reserveWarning: String? {
        guard source == .identity, amountDuffs > 0, let fee, let nativeBalance, let credits = amountCredits,
              AmountRules.check(amount: credits, source: .identity, balance: nativeBalance, fee: fee)
              == .okWithReserveWarning else { return nil }
        return Self.reserveWarningText
    }

    var isAmountLocked: Bool { SendPairPolicy.isPaymentRequest(destination) }
    var isMaxVisible: Bool { !isAmountLocked }
    var isKeypadVisible: Bool { !isAmountLocked }

    var lockedCaption: String? {
        isAmountLocked ? String(localized: "The amount is set by the payment request.", comment: "Send › Enter amount: note under the amount: the payment request fixes it, so it cannot be edited.") : nil
    }

    /// Under the amount: why it cannot continue. Under an open fee-failure dialog there is no line (AC-01b). A Core to
    /// Shielded Max before the chain syncs says so next, in the old Send's words, in any state of the Max; then the
    /// fee failure's heading after Close. Otherwise a Max tap that found nothing says why first, in every state and on
    /// every route, so the tap never looks ignored; the line goes with the next change (`maxNotice`).
    var amountErrorMessage: String? {
        if isFeeFailureDialogPresented { return nil }
        if isDrainWaitingForSync { return CoreShieldedDrainService.ServiceError.requiresSync.localizedDescription }
        // A contact payment's own reasons: Continue's refusal or Send's Max reason, the minimum, feature 1's refusal.
        if let refusalMessage { return refusalMessage }
        if state == .feeFailed { return Self.feeFailureHeading }
        if state == .identityUnverified { return Self.identityUnverifiedText }
        if let maxNotice { return maxNotice }
        switch state {
        case .notEnough:
            // Send's own not enough wins; otherwise a blocking refusal of the last Continue says why.
            if !isLiveNotEnough, let reason = confirmRefusalReason { return reason }
            // Within the balance less the fee but above one transition's ceiling (notes or maximum withdrawal): old Send's words.
            if let ceiling = facts.aboveShieldedCeiling, fitsBalanceLessFee {
                return SendViewModel.shieldedSpendLimitMessage(
                    ceiling, feeKind: route.flatMap(ExternalSendExecutor.shieldedFeeKind))
            }
            return Self.balanceNotEnoughText
        case .belowMinimum:
            return Self.minimumAmountText(route.flatMap(Self.minimumDuffs) ?? 0)
        // The dialog says it once per failure streak; while the failure lasts, Send keeps saying it (above).
        case .feeFailed:
            return nil
        case .withdrawalRefused:
            return withdrawalRefusalMessage
        // A planned Max's own notice, only while that Max is ready; a typed amount, the last Continue's reason.
        case .ready:
            if isMax { return maxPlanNotice }
            // A live verdict (an earlier spend still confirming) wins over the last Continue's reason.
            if facts.funding == .waitsForEarlierPayment { return NotSentReason.earlierPaymentPending.localizedMessage }
            return confirmRefusalReason
        case .amountEmpty, .estimating, .maxUnavailable, .sourceNotRead, .identityUnverified:
            return nil
        }
    }

    /// The SDK's refusal of the amount on screen, as the old Send words it: its range when the amount is outside it,
    /// otherwise its reason.
    private var withdrawalRefusalMessage: String? {
        guard case .refusedBySDK(let check) = facts.funding else { return nil }
        return PlatformWithdrawalAmountPolicy.validationMessage(
            requestedCredits: check.amountCredits, state: .resolved(check), localShortfallMessage: nil,
            unavailableMessage: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
    }

    /// A contact payment's refusal message, which wins over the state's own; the one action under it is
    /// `isFeeRetryOffered`'s rule.
    private var refusalMessage: String? {
        if let refusal = contactContinueRefusal ?? sendMaxRefusal { return refusal.message }
        if let message = contactMinimumMessage { return message }
        return contactPlanRefusal
    }

    private var isContact: Bool {
        if case .dashPayContact = destination.type { return true }
        return false
    }

    /// A contact payment is more than its transfer fee: refused on Send, before any PIN, when the amount (a Max's
    /// planned credits) is not more than the smallest transfer fee (AC-07). An unread fee refuses nothing (OD-38).
    private var contactMinimumMessage: String? {
        guard isContact, let fee = contactFeeCredits else { return nil }
        let credits: UInt64
        if case .planned(let planned?, _) = facts.max {
            credits = planned
        } else {
            let (value, overflow) = amountDuffs.multipliedReportingOverflow(
                by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
            credits = overflow ? .max : value
        }
        guard credits > 0, !ContactPaymentMinimum.passes(amountCredits: credits, feeCredits: fee) else { return nil }
        return ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: fee)
    }

    /// From `facts` and the amount alone. An unread balance or fee is the fee failure (Try again), and so is an unknown
    /// funding verdict, except for a typed amount the balance cannot pay with its fee, which is not enough. A source
    /// held after a transfer, and Identity Shielded or a contact's Shielded not read, is not read (no failure).
    var state: State {
        if isIdentityUnverified { return .identityUnverified }
        if facts.balance == .loading { return .estimating }
        if facts.balance == .held { return .sourceNotRead }
        if source == .identityShielded || (source == .shielded && isContact), facts.balance == .unknown {
            return .sourceNotRead
        }
        if route?.isDecidedBySDKPreflight == true { return sdkDecidedState }
        // An empty source is not enough before any fee answer, but a Max that found nothing with a reason says it (Try again).
        if facts.balance == .known(0) { return facts.max == .unplanned && maxNotice != nil ? .maxUnavailable : .notEnough }
        if facts.fee == .pending { return .estimating }
        if facts.fee == .failed || facts.balance == .unknown { return .feeFailed }
        // A contact's Max that could not be planned, with a reason of the contact payment's own: feature 1's, Send's
        // own not-active reason, or a Continue refusal that cannot continue (AC-06, AC-08, AC-17). Checked before an
        // empty amount, which such a Max leaves.
        if isContact, facts.max == .unplanned {
            if facts.funding == .pending { return .estimating }
            let explained = contactPlanRefusal != nil || sendMaxRefusal != nil
                || contactContinueRefusal?.canContinue == false
            if explained { return .notEnough }
        }
        // A Max that found nothing, on an empty field too: why, or the fee failure when nothing could be read.
        if facts.max == .unplanned { return maxNotice == nil ? .feeFailed : .maxUnavailable }
        // An unknown funding verdict fails too, but not a typed amount above the balance less the fee (a Max is sized).
        // A typed amount refused for an earlier payment still pending keeps that reason, not the fee failure: the
        // ceiling waits for the same payment, and Continue plans again.
        if facts.funding == .unknown && (amountDuffs == 0 || isMaxAmount || fitsBalanceLessFee),
           !(facts.confirmRefusal?.waitsForEarlierPayment == true && !isMax && amountDuffs > 0) { return .feeFailed }
        if amountDuffs == 0 { return .amountEmpty }
        // An amount whose route minimum cannot be read is not checked, so it does not go (Try again).
        if let route, ExternalSendExecutor.routeMinimum(route) == .unreadable { return .feeFailed }
        if let minimum = route.flatMap(Self.minimumDuffs), amountDuffs < minimum { return .belowMinimum }
        if isMax { return facts.funding == .refused ? .notEnough : .ready }
        return isAffordable && facts.confirmRefusal?.blocksContinue != true ? .ready : .notEnough
    }

    /// Send's own read says not enough (the balance less the fee, or the funding step), whatever the last Continue said.
    private var isLiveNotEnough: Bool { !isAffordable }

    /// The reason the last Continue gave for the typed amount; nil when it gave none Send shows in its own words.
    private var confirmRefusalReason: String? {
        switch facts.confirmRefusal {
        case .shielded(let refusal)?: return refusal.typedReason
        case .notEnough?: return Self.balanceNotEnoughText
        case let .stillConfirming(confirming, nothingUsableYet)?:
            return SendAmountError.fundsStillConfirming(confirming, nothingUsableYet: nothingUsableYet).errorDescription
        case .coreMarked?, nil: return nil
        }
    }

    /// Platform to Core: the SDK's answer for the exact amount on screen alone decides. The balance read when Send
    /// opened (zero included) is not asked: funds can arrive while Send is open, and the SDK reads them on chain.
    /// A Max that could not be planned again is not sent: its lookup's answer says why (`maxNotice`), and Try again
    /// or Max plans it again.
    private var sdkDecidedState: State {
        if facts.max == .unplanned { return maxNotice == nil ? .feeFailed : .withdrawalRefused }
        if amountDuffs == 0, !isMax { return .amountEmpty }
        switch facts.funding {
        case .refusedBySDK: return .withdrawalRefused
        // Only a Shielded source's ceiling waits for an earlier payment; Platform to Core never reads it.
        case .unknown, .waitsForEarlierPayment: return .feeFailed
        // The verdict for this amount is being asked: the last fee keeps the state, and Continue stays off.
        case .pending: return facts.knownFee == nil ? .estimating : .ready
        case .ok: return facts.knownFee == nil ? .feeFailed : .ready
        // An amount too large to count in credits: no balance holds it.
        case .refused: return .notEnough
        }
    }

    /// The Core source cannot send during a restored wallet's first sync; the other sources can.
    var isBlockedBySync: Bool { source == .core && isInitialRestoreSyncRunning }

    /// A Core to Shielded Max (the drain) is held while the chain is not synced, waiting for its plan or planned
    /// before a block: the drain refuses before it (`CoreShieldedDrainService.ServiceError.requiresSync`). A typed
    /// amount on the route is not held.
    private var isDrainWaitingForSync: Bool { route == .coreToShielded && facts.max != nil && !isChainSynced }

    /// A Max plan is running: its amount is not in yet.
    var isPlanningMax: Bool { facts.max == .planning || facts.max == .replanning }

    /// Off while the funding check of the amount is pending, even with a known fee, and while a drain Max waits for
    /// the chain to sync.
    var isContinueEnabled: Bool {
        state == .ready && facts.funding != .pending && !isContinuing && !isBlockedBySync && !isPlanningMax
            && !isDrainWaitingForSync
            && contactMinimumMessage == nil && contactPlanRefusal == nil && sendMaxRefusal == nil
            && contactContinueRefusal?.canContinue ?? true
    }
    /// Progress on the payment request's Continue button, which has no keypad. The keypad's Continue shows progress
    /// only while Continue prepares (`isKeypadLocked`): DashUIKit's keypad locks its keys with the same flag, so a
    /// wait for an estimate leaves that Continue off, without progress.
    var isContinueLoading: Bool { state == .estimating || isContinuing }
    /// The keypad stops taking keys only while Continue prepares the amount on screen. A check that waits for typing
    /// to settle (the Platform to Core pause, a first fee) only keeps Continue off: a key tapped meanwhile is the
    /// next edit, and dropping it would check and send a shorter amount.
    var isKeypadLocked: Bool { isContinuing }
    /// Off while a Max plan runs, so a second tap cannot start a plan that races the first one, and while Continue
    /// prepares, so Confirm opens for the amount that was on screen when Continue was tapped.
    var isMaxEnabled: Bool {
        !isAmountLocked && !isContinuing && !isPlanningMax && state != .estimating && state != .feeFailed
            && state != .sourceNotRead
            && identityMaxResult != .disabledReserveSpent
    }

    // MARK: - Actions

    /// The linked amount is filled before the first await, in the unit on screen then, and the starting source is
    /// applied only when the user picked none while the reads ran: input made during loading is newer and stays.
    func load() async {
        guard !didLoad, !isClosed else { return }
        didLoad = true
        if let linked = destination.amountDuffs {
            amountDuffs = linked
            amountText = shownText(forDuffs: linked)
        }
        // A source operation: a source picked while the balances are read cancels it, and the pick stays.
        sourceTask?.cancel()
        let reading = Task {
            let identity = await currentIdentity.currentIdentityRead()
            let core = await balances.spendableBalance(of: .core)
            let shielded = await balances.spendableBalance(of: .shielded)
            let platform = await balances.spendableBalance(of: .platform)
            // A pick overtook this load: its read of the identity is newer than this one, which changes nothing.
            guard !Task.isCancelled else { return }
            adopt(SendPairFacts(read: identity))
            // A contact's starting source reads the policy with the identity just read.
            let contactStart = isContact ? await contactStartingSource() : nil
            guard !Task.isCancelled else { return }
            if contactStart?.awaitsRead == true { awaitContactSourceRead() }
            let starting = contactStart?.start ?? SendPairPolicy.startingSource(
                destination: destination, balances: SendBalances(core: core, shielded: shielded, platform: platform),
                pinned: pinnedSource, facts: pairFacts)
            await readSource(starting.source) {
                self.sourceChangedNotice = starting.sourceChanged
                    ? self.changedNotice(replacing: self.pinnedSource, with: starting.source) : nil
                await self.runEstimate()
            }
        }
        sourceTask = reading
        await reading.value
        isStartingSourceSettled = true
        if rereadsWhenStartingSourceSettles {
            rereadsWhenStartingSourceSettles = false
            await rereadSource()
        }
        rereadIfReadableMeanwhile()
        // A read that became real while the load ran had no settled source to move from.
        await switchToIdentityShieldedIfDue()
    }

    /// A contact's starting source (AC-05, OD-04, OD-29): Identity Shielded when the policy lets it pay (a Current
    /// identity is read) and its balance is read and more than the smallest transfer fee, otherwise Shielded, also when
    /// neither is read. `awaitsRead`: Shielded only because a read is missing, which the first real read may change
    /// (`switchToIdentityShieldedIfDue`).
    /// Logged only when `load` will use it: a pick that cancelled the load has the screen.
    private func contactStartingSource() async -> (start: StartingSource, awaitsRead: Bool) {
        let verdict = await contactSourceVerdict()
        let start = StartingSource(source: verdict.source, sourceChanged: false)
        guard !Task.isCancelled else { return (start, !verdict.isDecided) }
        switch verdict.source {
        case .identityShielded: log("Contact payment Send: starts on identityShielded")
        case .shielded: log("Contact payment Send: starts on shielded, \(verdict.reason)")
        case .core, .platform, .identity: break
        }
        return (start, !verdict.isDecided)
    }

    /// What a read of Identity Shielded's balance and the transfer fee says a contact is paid from, by the starting
    /// source's policy. `isDecided`: a real read answered (a balance read against a fee read, or a known Current
    /// identity that cannot pay); not while the balance (held or unknown), the fee or the Current identity is not read.
    private func contactSourceVerdict() async -> (source: SendSource, isDecided: Bool, reason: String) {
        let identityShielded = await balances.spendableBalance(of: .identityShielded)
        let fee = readContactFee()
        let identityCredits = identityShielded.map {
            $0.multipliedReportingOverflow(by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        }
        // Whether Identity Shielded can pay at all is the policy's answer, as for every other reader of a source.
        let identityShieldedPays = SendPairPolicy.decide(
            source: .identityShielded, destination: destination, facts: pairFacts).route != nil
        if identityShieldedPays, let identityCredits, !identityCredits.overflow, let fee,
           identityCredits.partialValue > fee {
            return (.identityShielded, true, "identityShielded above the transfer fee")
        }
        if !identityShieldedPays {
            return (.shielded, pairFacts.isIdentityKnown, "identityShielded does not pay this contact")
        }
        if identityCredits == nil { return (.shielded, false, "identityShielded not read") }
        if fee == nil { return (.shielded, false, "transfer fee not read") }
        return (.shielded, true, "identityShielded not above the transfer fee")
    }

    /// `load` started a contact's Send on Shielded for a read that is missing: the first real read decides once more,
    /// unless the holder touched Send first. Asked on Identity Shielded's readable event, on a fee read for the first
    /// time, and when the runtime starts or the identity's snapshot changes (`contactSourceInputsChanged`). A fee that
    /// keeps failing with the runtime up has no event: Send stays on Shielded.
    private func awaitContactSourceRead() {
        if let sourceLock {
            log("Contact payment Send: stays on shielded, \(sourceLock.logName) before Identity Shielded was read")
            return
        }
        awaitsContactSourceRead = true
        contactSourceIdentityKnownAtWait = pairFacts.isIdentityKnown
    }

    /// Reads the Current identity and checks it is the one the wait is for (its id and wallet); the first known read of
    /// a wait that began without one is adopted and scopes the wait from then on. Another identity ends the wait.
    private func isContactSourceIdentityInScope() async -> Bool {
        let identity = SendPairFacts(read: await currentIdentity.currentIdentityRead())
        guard awaitsContactSourceRead else { return false }
        guard walletGeneration() == openedWalletGeneration else {
            endContactSourceWait("stays on shielded, the wallet changed since Send opened")
            return false
        }
        guard identity.isIdentityKnown else { return false }
        guard contactSourceIdentityKnownAtWait else {
            adopt(identity)
            contactSourceIdentityKnownAtWait = true
            return true
        }
        guard identity.ownIdentityID == pairFacts.ownIdentityID,
              identity.ownIdentityWalletId == pairFacts.ownIdentityWalletId else {
            endContactSourceWait("stays on shielded, the Current identity changed since Send opened")
            return false
        }
        return true
    }

    /// Ends the wait without a move; logged once.
    private func endContactSourceWait(_ reason: String) {
        guard awaitsContactSourceRead else { return }
        awaitsContactSourceRead = false
        log("Contact payment Send: \(reason)")
    }

    /// Whether the move may happen at this moment: still awaiting, untouched, open, settled on Shielded, and no
    /// fee-failure dialog over Send. Checked after every await of the move and right before it.
    private var canSwitchNow: Bool {
        awaitsContactSourceRead && sourceLock == nil && !isClosed && isStartingSourceSettled && source == .shielded
            && !isFeeFailureDialogPresented
    }

    /// The holder touched Send (`SourceTouch`): the source on screen stays; only a pick changes it from now on
    /// (MO-1239 AC-1). A linked amount is no touch. The screen calls it as the tap lands, before the action's own
    /// Task runs, and each action calls it again; the flow calls it when a sheet opens over Send.
    func lockSource(_ touch: SourceTouch) {
        guard sourceLock == nil else { return }
        sourceLock = touch
        endContactSourceWait("stays on shielded, \(touch.logName) before Identity Shielded was read")
    }

    /// The one entry for the holder's actions on Send's screen: the action locks the source as it lands, before any
    /// Task of its own runs, then runs. Each action's method locks too, for its other callers.
    func perform(_ action: SendUserAction) {
        lockSource(action.touch)
        switch action {
        case .keypad(let text): Task { await keypadInput(text) }
        case .max: Task { await tapMax() }
        case .continuing: Task { await proceed() }
        case .unit(let unit): setUnit(unit)
        case .tryAgain: Task { await retryFee() }
        case .closeFeeDialog: dismissFeeFailureDialog()
        case .payViaCore: payViaCore()
        }
    }

    /// One way, once (MO-1239 AC-1): a contact's Send that started on Shielded for a missing read (`awaitsRead`)
    /// moves to Identity Shielded when the first real read says it pays more than the smallest transfer fee, by the
    /// starting source's policy (`contactSourceVerdict`). A real read that decides either way ends it, so a later hold
    /// or a lower balance never moves it back; so does a touch (`lockSource`), or a Current identity other than the one
    /// Send read (its id and wallet). `canSwitchNow` is checked after every await here and right before the move; a
    /// fee-failure dialog over Send holds the move, and both its exits are touches. The move is a source operation
    /// (`readSource`): it cancels a Shielded estimate still running, and estimates on Identity Shielded, so the fee and
    /// the minimum are its own.
    private func switchToIdentityShieldedIfDue() async {
        guard canSwitchNow else { return }
        guard await isContactSourceIdentityInScope(), canSwitchNow else { return }
        let verdict = await contactSourceVerdict()
        guard canSwitchNow, verdict.isDecided else { return }
        // The balance just read is the Current identity's: it must still be the one Send waits for.
        guard await isContactSourceIdentityInScope(), canSwitchNow else { return }
        guard verdict.source == .identityShielded else {
            endContactSourceWait("stays on shielded, \(verdict.reason)")
            return
        }
        awaitsContactSourceRead = false
        log("Contact payment Send: switched to identityShielded on its first read")
        announce(String(localized: "Paying from Identity Shielded", comment: "Send › paying a contact: VoiceOver announcement when the screen moves the source to the identity's private balance once that balance is read. Identity Shielded is the name of that balance."))
        await readSource(.identityShielded) {
            await self.runEstimate()
        }
    }

    func setUnit(_ newUnit: InternalTransferUnit) {
        lockSource(.unitToggle)
        guard newUnit != unit, newUnit == .dash || isFiatAvailable else { return }
        unit = newUnit
        guard amountDuffs > 0 else {
            amountText = ""
            return
        }
        amountText = shownText(forDuffs: amountDuffs)
    }

    /// Ignored while Continue prepares (the keypad is disabled then too), so the amount stays the one being prepared.
    func setAmountText(_ text: String) async {
        lockSource(.keypad)
        guard !isAmountLocked, !isContinuing else { return }
        clearContinuableContactRefusal()
        let value = amountValue(of: text)
        amountText = text
        // One mutation, before the amount changes: the SDK's verdict (and a fee that failed with its refusal) was
        // for the previous amount and decides nothing for this one until asked again, so no state in between reads
        // the old refusal's failed fee as a fee failure.
        maxNotice = nil
        maxPlanNotice = nil
        preparationFailed = false
        var next = facts
        next.max = nil
        next.confirmRefusal = nil
        next.aboveShieldedCeiling = nil
        if route?.isDecidedBySDKPreflight == true {
            next.funding = .pending
            if next.fee == .failed { next.fee = .pending }
        }
        facts = next
        switch unit {
        case .dash: amountDuffs = Self.duffs(of: value) ?? 0
        case .fiat: amountDuffs = value > 0 ? (converter.duffs(forFiat: value) ?? 0) : 0
        }
        await runEstimate(reusingKnownFee: true)
    }

    /// The keypad's next text. A longer text that needs more decimals than the unit has is refused; a shorter
    /// one always passes, so a unit switch cannot lock the field.
    func keypadInput(_ text: String) async {
        lockSource(.keypad)
        guard text.count < amountText.count || fitsPrecision(text) else { return }
        await setAmountText(text)
    }

    /// Reads the source balance again first, as Try again does, so the Max plan and the balance it is checked
    /// against come from one read.
    /// A source picked while it runs overtakes it, so no Max plan of the earlier source lands; an amount typed during
    /// the read clears the tap (`setAmountText`), and that newer amount stays. A tap on an amount that already is a
    /// Max plans it again (`.replanning`), so a plan that finds nothing keeps it a Max that is not sent (`.unplanned`).
    func tapMax() async {
        lockSource(.max)
        guard isMaxEnabled else { return }
        maxNotice = nil
        preparationFailed = false
        // A Max is a new amount: a refusal Continue could help was about the old one.
        clearContinuableContactRefusal()
        let intent: SourceFacts.Max = isMaxAmount ? .replanning : .planning
        await readSource(source, max: intent) {
            if self.facts.max == intent { guard await self.replanMax() else { return } }
            await self.runEstimate()
        }
    }

    /// A pick from Select source, with the Current identity read its row was judged by (`facts`): Send takes that
    /// read as its own, newer one, so the pick and every decision after it (the route, the To row) read one fact.
    /// Picking the source already on screen is no change: a refusal of the amount on it (Confirm's, or preparation's)
    /// and the Max request (`rereadIntent`) stay.
    func pickSource(_ newSource: SendSource, facts picked: SendPairFacts) async {
        lockSource(.sourcePicker)
        guard !isClosed else { return }
        // A pick's read that does not know the Current identity keeps Send's known one (`adopted`).
        let facts = pairFacts.adopted(picked)
        // A refused pick changes nothing, its read included; a taken one adopts the read before its source read
        // cancels a running load, so no older read lands after it.
        guard case .route = SendPairPolicy.decide(source: newSource, destination: destination, facts: facts) else {
            DWLogger.log("External send: a picked source cannot pay this destination")
            return
        }
        adopt(facts)
        pickCount += 1
        // The identity line goes with a pick only when the pick's own read knew the Current identity: the adopted
        // facts may carry Send's older read, which the line already doubted.
        if picked.isIdentityKnown { isIdentityUnverified = false }
        let isSameSource = newSource == source
        sourceChangedNotice = nil
        maxNotice = nil
        clearContinuableContactRefusal()
        if !isSameSource { preparationFailed = false }
        await readSource(newSource, max: isSameSource ? rereadIntent : isMaxAmount ? .replanning : nil,
                         confirmRefusal: isSameSource ? self.facts.confirmRefusal : nil) {
            guard await self.replanMaxIfStillMax() else { return }
            await self.runEstimate()
        }
    }

    /// Confirm found the balance no longer covers the binding fee: read the balance again, plan a Max amount
    /// again and estimate once more. A typed Core to Core amount, whose binding fee Send never sees, stays not enough
    /// until it or the source changes. A typed Shielded amount is refused by the SDK's plan, which Send does not run:
    /// it shows that plan's reason and stays ready (`confirmReportedRefusal`). On every other route preparation refused
    /// it only by checks Send makes too
    /// (`ExternalSendExecutor.preparationChecksAsSendDoes`): Send's re-check decides it, so an amount it now accepts is
    /// ready, and the next Continue checks it again. A typed Platform to Core amount is asked of the SDK again at
    /// once, so its reason shows. It carries only refusals before anything is sent (preparation's, Confirm's Identity
    /// reserve check, a Max not confirmed at send); a typed amount refused at send is a Send failed outcome instead.
    func confirmReportedNotEnough() async {
        await confirmReportedRefusal(source == .shielded ? .notEnough : .coreMarked)
    }

    /// Confirm's SDK plan refused a typed Shielded amount: its reason (`ShieldedRefusal.typedReason`) shows under the
    /// amount, and Continue plans it again, unless the refusal keeps Continue off (`blocksContinue`). An earlier
    /// payment still pending stays that reason through funding reads it makes unreadable (`ConfirmRefusal`).
    func confirmReportedAmountRefused(_ refusal: ShieldedRefusal) async {
        await confirmReportedRefusal(.shielded(refusal))
    }

    /// A typed amount on a route Send does not re-check as preparation does is marked. Core to Core stays marked,
    /// with Continue off, until the amount or the source changes. A Shielded source's refusal is the SDK plan's of the
    /// notes as they were: its reason (the balance's, by default) shows until an edit, a source change or the next
    /// Continue, which plans again; only `blocksContinue` keeps Continue off.
    private func confirmReportedRefusal(_ refusal: ConfirmRefusal) async {
        guard !isClosed else { return }
        let wasMax = isMaxAmount
        if route?.isDecidedBySDKPreflight == true, !wasMax {
            askSDKAgain()
            await preparationRecheck?.value
            return
        }
        let marksRefusal = !(route.map(ExternalSendExecutor.preparationChecksAsSendDoes) ?? false)
        let kept = marksRefusal ? refusal : nil
        await readSource(source, max: wasMax ? .replanning : nil, confirmRefusal: wasMax ? nil : kept) {
            // A typed amount was marked refused when the read began; an amount typed during the read cleared it.
            let isStillMax = self.facts.max == .replanning
            guard await self.replanMaxIfStillMax() else { return }
            // A Max planned again that left a typed amount keeps only a refusal that keeps Continue off.
            if isStillMax { self.facts.confirmRefusal = kept?.blocksContinue == true && !self.isMax ? kept : nil }
            await self.runEstimate()
        }
    }

    /// A contact payment's plan no longer held at Confirm, with nothing sent (AC-14): the balance is read again and a
    /// Max planned again, and the same amount is offered for a new review, with no text; the plan made at the next
    /// Continue decides whether it fits.
    func confirmReportedPlanChanged() async {
        clearContinuableContactRefusal()
        await rereadSource()
    }

    /// Continue's prepare found the source held after a transfer, with nothing planned (a hold that started while Send
    /// was open): the source is read again, so Send says it is not read, and reads it once more when the hold ends.
    func confirmReportedSourceHeld() async {
        clearContinuableContactRefusal()
        await rereadSource()
    }

    /// Continue for a contact was refused: the refusal shows on the error line, with the contact, the
    /// source and the amount kept (AC-06, AC-07, AC-20).
    func confirmReportedContactRefusal(_ refusal: ContactPrepareRefusal) {
        contactContinueRefusal = refusal
    }

    /// The smallest transfer fee for a contact's Send: read once, then kept; read again while it could not be read.
    /// nil for any other destination.
    private func readContactFee() -> UInt64? {
        guard isContact else { return nil }
        if contactFeeCredits == nil { contactFeeCredits = contactSmallestFee() }
        return contactFeeCredits
    }

    private func clearContinuableContactRefusal() {
        if contactContinueRefusal?.canContinue == true { contactContinueRefusal = nil }
    }

    /// Only coins still confirming would fund the Core lock Continue prepared: a typed amount says so under it until an
    /// edit, a source change or the next Continue, which prepares again; a Max is planned again, and its plan says the
    /// same (`SendMaxPlanner`).
    func confirmReportedStillConfirming(_ confirmingDuffs: UInt64, nothingUsableYet: Bool) async {
        await confirmReportedRefusal(.stillConfirming(confirmingDuffs, nothingUsableYet: nothingUsableYet))
    }

    /// The send was refused for the restore sync: reads the gate again, as the refusal can come before its sync state
    /// change reaches Send.
    func confirmReportedRestoreSync() {
        isInitialRestoreSyncRunning = initialRestoreSyncNow()
    }

    /// Preparation at Continue failed: Send shows that the fee could not be calculated, and Try again estimates anew.
    /// A typed Platform to Core amount is asked about again at once instead (its fee quote fails on a refusal too),
    /// with Continue off meanwhile: a refusal shows the SDK's reason or range; an acceptance shows the fee failure
    /// with Try again (`preparationFailed`), as preparation just failed on it.
    /// A Max line is not cleared here: every way out of the failure is a source read, whose next answer about the
    /// amount ends it (the re-ask still running replaces nothing).
    func confirmReportedFeeFailure() {
        guard !isClosed else { return }
        guard route?.isDecidedBySDKPreflight == true, !isMaxAmount else {
            facts.fee = .failed
            return
        }
        preparationFailed = true
        askSDKAgain()
    }

    /// Asks the SDK about the Platform to Core amount on screen again, with Continue off meanwhile.
    private func askSDKAgain() {
        var asking = facts
        asking.fee = .pending
        asking.funding = .pending
        facts = asking
        preparationRecheck = Task { await rereadSource() }
    }

    /// The SDK's re-ask after a Platform to Core preparation failure (`confirmReportedFeeFailure`); a newer source
    /// operation overtakes it.
    private(set) var preparationRecheck: Task<Void, Never>?

    /// The flow left this Send (it ended, or went back to Address): `close()` was called.
    private(set) var isClosed = false

    /// Ends this Send: every running read, plan and check is cancelled, and no source or amount operation starts
    /// after it, so nothing keeps asking the wallet or the SDK for a screen that is gone.
    func close() {
        isClosed = true
        sourceTask?.cancel()
        amountTask?.cancel()
        fundingLimitRead?.cancel()
        preparationRecheck?.cancel()
    }

    /// The dialog's Try again: closes it, reads the balance again and estimates anew: the last read may be stale,
    /// not only failed. A Max is planned again on the new balance. A failure of this retry stays in the streak, so
    /// the dialog does not reopen for it.
    /// When Try again answers the identity line (`identityUnverified`), the Current identity is read again first, so
    /// the To row and the next Continue carry the fresh read; on every other line the read Send has stays.
    func retryFee() async {
        lockSource(.tryAgain)
        isFeeFailureDialogPresented = false
        preparationFailed = false
        if isIdentityUnverified {
            guard await rereadIdentity() else { return }
        }
        await rereadSource()
    }

    /// The one writer of `pairFacts`: only a read that knows the Current identity replaces a known one.
    private func adopt(_ facts: SendPairFacts) {
        pairFacts = pairFacts.adopted(facts)
    }

    /// Reads the Current identity again for the identity line. The line, and Continue off with it, stays until a read
    /// that knows the identity lands in `pairFacts`. A pick made meanwhile brings its own, newer read and wins; a read
    /// under which the source on screen has no route changes nothing, as a refused pick does. Returns whether the read
    /// landed.
    private func rereadIdentity() async -> Bool {
        let picks = pickCount
        let facts = SendPairFacts(read: await currentIdentity.currentIdentityRead())
        guard pickCount == picks, !isClosed else { return false }
        guard facts.isIdentityKnown else {
            DWLogger.log("External send: Try again could not read the Current identity yet")
            return false
        }
        guard case .route = SendPairPolicy.decide(source: source, destination: destination, facts: facts) else {
            DWLogger.log("External send: the source on screen cannot pay this destination on the fresh identity read")
            return false
        }
        adopt(facts)
        isIdentityUnverified = false
        return true
    }

    /// Continue could not confirm whose the destination identity is: Send says so until Try again or a source pick.
    func confirmReportedIdentityUnverified() {
        guard !isClosed, route == .coreToIdentity else { return }
        isIdentityUnverified = true
    }

    /// Send offers Try again under the amount while the fee or balance cannot be read and the dialog is closed, unless
    /// the line already carries another way on: «Pay via Core», or a refusal the next Continue cannot clear (Max, the
    /// contact minimum, a plan refusal, a contact who cannot be paid), which a new amount or source answers. A Continue
    /// refusal that the next Continue may clear keeps Try again under it, since Continue waits for the fee: a failed
    /// read never leaves the holder without a way to read again (AC-01b; SCR-04: one action under the message). Also
    /// while the SDK refuses a Platform to Core amount (a refusal can be a balance read that failed), and while a Max
    /// found nothing with a reason.
    var isFeeRetryOffered: Bool {
        guard !isDrainWaitingForSync, !isPayViaCoreVisible else { return false }
        // A contact refusal on the line decides first, whatever the state: Try again only under a Continue refusal
        // the next Continue can clear.
        if refusalMessage != nil, contactContinueRefusal?.canContinue != true { return false }
        if state == .withdrawalRefused || state == .maxUnavailable || state == .identityUnverified { return true }
        guard state == .feeFailed, !isFeeFailureDialogPresented else { return false }
        if let refusal = contactContinueRefusal { return refusal.canContinue }
        return refusalMessage == nil
    }

    /// The dialog's Close: the dialog stays closed for the rest of the failure streak.
    func dismissFeeFailureDialog() {
        lockSource(.feeDialogClosed)
        isFeeFailureDialogPresented = false
    }

    func proceed() async {
        lockSource(.continuing)
        guard isContinueEnabled, !isClosed, let route else { return }
        // A refusal Continue could help belongs to the last Continue; a later return to Send shows only its own.
        clearContinuableContactRefusal()
        isContinuing = true
        // A reason the last Continue gave is replaced by this one's result.
        if facts.confirmRefusal?.blocksContinue != true { facts.confirmRefusal = nil }
        var sweepCredits: UInt64?
        if case .planned(let credits, _) = facts.max { sweepCredits = credits }
        await onContinue?(SendAmountRequest(route: route, destination: destination, amount: amountDuffs, isMax: isMax,
                                            sweepCredits: sweepCredits,
                                            isOwnIdentityDestination: isOwnIdentityDestination,
                                            ownIdentityWalletId: pairFacts.ownIdentityWalletId,
                                            isIdentityKnown: pairFacts.isIdentityKnown))
        isContinuing = false
        if rereadsWhenContinueEnds {
            rereadsWhenContinueEnds = false
            await rereadSource()
        }
    }

    #if DEBUG
    /// Lets a SwiftUI preview show a state without the balance, estimate and Max readers.
    func setPreview(source: SendSource, balanceDuffs: UInt64?, unit: InternalTransferUnit = .dash,
                    amountText: String, amountDuffs: UInt64, fee: UInt64?, isMax: Bool = false,
                    isEstimating: Bool = false, estimateFailed: Bool = false,
                    sourceChangedNotice: String? = nil, initialRestoreSyncRunning: Bool = false,
                    ownIdentityID: String? = nil, withdrawalRefusal: PlatformWithdrawalAmountCheck? = nil,
                    maxNotice: String? = nil, maxUnavailable: Bool = false, aboveShieldedCeiling: UInt64? = nil,
                    maxPlanNotice: String? = nil) {
        didLoad = true // the screen's `load()` would read the readers over this state
        pairFacts = SendPairFacts(ownIdentityID: ownIdentityID, ownIdentityHasUsername: ownIdentityID != nil)
        let route = SendPairPolicy.decide(source: source, destination: destination, facts: pairFacts).route
        var preview = SourceFacts(source: source, route: route)
        preview.balance = balanceDuffs.map { .known($0) } ?? .unknown
        preview.fee = isEstimating ? .pending : estimateFailed ? .failed : fee.map { .known($0) } ?? .failed
        preview.funding = withdrawalRefusal.map { .refusedBySDK($0) } ?? .ok
        if withdrawalRefusal != nil { preview.fee = .noAmount }
        preview.max = isMax ? .planned(sweepCredits: nil) : maxUnavailable ? .unplanned : nil
        if let aboveShieldedCeiling {
            preview.funding = .refused
            preview.aboveShieldedCeiling = aboveShieldedCeiling
        }
        self.maxNotice = maxNotice
        self.maxPlanNotice = maxPlanNotice
        facts = preview
        self.unit = unit
        self.amountText = amountText
        self.amountDuffs = amountDuffs
        self.sourceChangedNotice = sourceChangedNotice
        isInitialRestoreSyncRunning = initialRestoreSyncRunning
    }
    #endif

    // MARK: - Internals

    static let feeFailureHeading = String(localized: "Couldn't calculate the network fee", comment: "Send › Enter amount › fee error dialog: heading, the network fee could not be estimated.")
    static let identityUnverifiedText = NotSentReason.identityUnverified.localizedMessage
    static let feeFailureText = String(localized: "Check your connection and try again.", comment: "Send › Enter amount › fee error dialog: text under the heading, the connection failed.")

    // swiftlint:disable line_length
    static let reserveWarningText = String(
        localized: "This leaves less than the DashPay reserve. DashPay actions, like contact requests and profile updates, may stop working.", comment: "Send › Enter amount: warning that the amount leaves less than the DashPay reserve, which DashPay actions need.")
    // swiftlint:enable line_length

    /// A contact's title on the To card and Confirm's To row: its own name, or «Identity Shielded», the account it is
    /// paid on, when it has none, so its username is not shown twice (SCR-04, SCR-07).
    static func contactTitle(of target: ContactTarget) -> String {
        target.ownName ?? SendSource.identityShielded.title
    }

    /// The address with its first six and last five characters; a payment request names its host.
    static func shortAddress(of destination: Destination) -> String {
        if case .dashPayContact(let target) = destination.type { return target.shownUsername }
        let text = destination.text.isEmpty ? (destination.paymentRequestURL?.host ?? "") : destination.text
        guard text.count > 12 else { return text }
        return text.prefix(6) + "…" + text.suffix(5)
    }

    /// The whole address, then a payment request's URL on a line of its own.
    static func fullAddress(of destination: Destination) -> String {
        [destination.text, destination.paymentRequestURL?.absoluteString ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// The label, named as a payment request's recipient is (`BIP70InteractivePolicy.recipientName`): 🔒 for a
    /// verified merchant, "Unverified recipient" for an unsigned request, named or not; an unsigned name is cut to
    /// the To title's length here (the old confirm screen shows it whole). A link's own `label=`
    /// is the sender's text as well, so it is labelled unverified too: it shares the slot of a looked-up username on
    /// Send and Confirm and must not pass for one. Every non-ASCII character is spelled out. Never an Identity ID's: an
    /// identity is named only by Platform (its username) or by the wallet ("Your identity").
    static func label(of destination: Destination) -> String? {
        if case .dashPayContact(let target) = destination.type { return contactTitle(of: target) }
        guard destination.type != .identityID else { return nil }
        if let request = destination.verifiedRequest {
            // A signed request's verified name stays whole; an unsigned one's is the issuer's text, cut like a label.
            guard !request.isSecure else { return request.recipientName }
            return BIP70InteractivePolicy.recipientName(merchantName: request.merchantName.map(cut), isSecure: false)
        }
        guard let label = destination.label?.trimmingCharacters(in: .whitespacesAndNewlines),
              sanitized(label) != nil else { return nil }
        return BIP70InteractivePolicy.recipientName(merchantName: cut(label), isSecure: destination.isVerifiedMerchant)
    }

    /// The longest link label the To title shows once spelled out, in characters, before "...".
    static let labelMaxLength = 40

    /// The To title has no line limit: the sender's text alone is cut, so the unverified marking around it stays
    /// whole. Whole characters are kept while their spelled-out form (a 🙂 spells out as `\N{…}`) fits
    /// `labelMaxLength`, so a cut never ends inside a spelled-out name and is spelled out whole again. A first
    /// character whose name alone is longer is cut as its spelled-out text, back to its last whole name when there
    /// is one. Either way at most `labelMaxLength` characters show before "...".
    private static func cut(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.spellingOutUnicodeNames.count > labelMaxLength else { return text }
        var kept = ""
        for character in trimmed {
            let next = kept + String(character)
            guard next.spellingOutUnicodeNames.count <= labelMaxLength else { break }
            kept = next
        }
        guard kept.isEmpty, let first = trimmed.first else { return kept + "..." }
        var head = String(String(first).spellingOutUnicodeNames.prefix(labelMaxLength))
        if let close = head.lastIndex(of: "}") { head = String(head[...close]) }
        return head + "..."
    }

    /// A fetched payment request's note, and a link's `message=`, as every confirm screen shows a note
    /// (`BIP70InteractivePolicy.note`). A link's message is never signed (a verified merchant signs only its request's
    /// name), so it is always labelled unverified, on one line and capped. A contact has none: Confirm says
    /// the contact won't see who paid (SCR-07).
    static func note(of destination: Destination) -> String? {
        if case .dashPayContact = destination.type { return nil }
        if let request = destination.verifiedRequest { return request.note }
        guard let message = destination.message?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else { return nil }
        return BIP70InteractivePolicy.note(memo: message, isSecure: false)
    }

    /// The text the sender wrote, with every non-ASCII character spelled out by its Unicode name (a 🔒 reads
    /// `\N{LOCK}`), as the old Send shows a merchant name and memo, so no label can pass for the verified lock.
    private static func sanitized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed.spellingOutUnicodeNames
    }

    /// "Your identity" or the username of an Identity ID recipient; nil when it has neither. `isOwn` is Send's fact
    /// (`SendAmountRequest.isOwnIdentityDestination`), not the lookup's own read.
    static func recipientName(for recipient: IdentityRecipient, isOwn: Bool) -> String? {
        isOwn ? String(localized: "Your identity", comment: "Send › Enter amount: name of the recipient when the Identity ID is the user's own identity.") : recipient.username
    }

    /// The top-up note Confirm shows when the money goes to the Current identity (AC-12b); nil for someone else's
    /// identity. The Send screen does not repeat it. `isOwnIdentity` is Send's fact
    /// (`SendAmountRequest.isOwnIdentityDestination`).
    static func recipientNotice(isOwnIdentity: Bool) -> String? {
        guard isOwnIdentity else { return nil }
        return String(localized: "This tops up your own Identity credits.", comment: "Send › Confirm sheet: note that the payment tops up the credits of the user's own identity.")
    }

    /// Shielded's or Identity Shielded's balance turning readable or unreadable, once per turn each way: Shielded is
    /// readable once read and not held, Identity Shielded once its store has a balance; so a hold's start makes
    /// either unreadable and its end readable (SCR-04 «source not read»).
    static func sourceReadability(
        shielded: AnyPublisher<ShieldedBalanceState, Never>, holds: AnyPublisher<ShieldedHoldState, Never>,
        identityShielded: AnyPublisher<IdentityShieldedState, Never>
    ) -> AnyPublisher<SourceReadability, Never> {
        let shieldedReadable = shielded.combineLatest(holds)
            .map { $1.spendableCredits(of: 0, read: $0.credits) != nil }
            .removeDuplicates()
            .map { SourceReadability(source: .shielded, isReadable: $0) }
        let identityShieldedReadable = identityShielded
            .map { state -> Bool in
                if case .available = state { return true }
                return false
            }
            .removeDuplicates()
            .map { SourceReadability(source: .identityShielded, isReadable: $0) }
        return shieldedReadable.merge(with: identityShieldedReadable).eraseToAnyPublisher()
    }

    /// The live coordinator's `sourceReadability`, delivered on the main queue.
    static var liveSourceReadability: AnyPublisher<SourceReadability, Never> {
        let coordinator = PlatformAddressSyncCoordinator.shared
        return sourceReadability(
            shielded: coordinator.$shieldedBalanceState.eraseToAnyPublisher(),
            holds: coordinator.$shieldedHolds.eraseToAnyPublisher(),
            identityShielded: coordinator.identityShielded.$state.eraseToAnyPublisher()
        ).receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    /// Whole duffs of a DASH amount; nil when it does not fit in `UInt64`.
    nonisolated static func duffs(of dash: Decimal) -> UInt64? {
        let scaled = (dash * .duffs).whole
        guard scaled >= 0, scaled <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: scaled).uint64Value
    }

    /// `value` as amount text: at most `digits` decimals, no grouping, `decimalSeparator`.
    private func typed(_ value: Decimal, digits: Int) -> String {
        InternalTransferViewModel.formatTyped(value, fractionDigits: digits)
            .replacingOccurrences(of: ".", with: decimalSeparator)
    }

    /// The amount `text` holds; 0 unless the whole text is digits with at most one `decimalSeparator`, so a numeric
    /// prefix (`1x`, a second separator, another locale's separator) is no amount.
    private func amountValue(of text: String) -> Decimal {
        let parts = text.components(separatedBy: decimalSeparator)
        guard parts.count <= 2, parts.allSatisfy({ $0.allSatisfy { ("0" ... "9").contains($0) } }),
              parts.contains(where: { !$0.isEmpty }) else { return 0 }
        return Decimal(string: parts.joined(separator: "."), locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    /// Whether `text` has no more decimals than the unit has.
    private func fitsPrecision(_ text: String) -> Bool {
        let parts = text.components(separatedBy: decimalSeparator)
        return parts.count < 2 || parts[1].count <= (unit == .dash ? 8 : 2)
    }

    /// Why an amount below `minimum` cannot be sent: Send's words for a typed amount and the Max planner's for a Max.
    static func minimumAmountText(_ minimum: UInt64) -> String {
        String(localized: "The minimum amount you can send is \(minimum.formattedDashAmount)", comment: "Send › Enter amount: error under the amount. %@ = the smallest amount that can be sent, with its currency.")
    }

    /// The smallest amount the send path takes on `route` (`ExternalSendExecutor.routeMinimum`), in duffs rounded up;
    /// nil where it takes any, or where the minimum cannot be read now (Send then shows the fee failure).
    @MainActor
    static func minimumDuffs(_ route: SendRoute) -> UInt64? {
        switch ExternalSendExecutor.routeMinimum(route) {
        case .credits(let credits): return PlatformWithdrawalAmountPolicy.minimumDuffs(credits)
        case .none, .unreadable: return nil
        }
    }

    /// Not asked for Platform to Core, which the SDK's answer decides (`sdkDecidedState`).
    private var isAffordable: Bool { facts.funding != .refused && fitsBalanceLessFee }
    /// The amount fits the source's balance less the fee, each in the source's own unit.
    private var fitsBalanceLessFee: Bool {
        guard let fee, let nativeBalance, let native = source == .identity ? amountCredits : amountDuffs else { return false }
        return AmountRules.check(amount: native, source: source, balance: nativeBalance, fee: fee) != .notEnough
    }

    /// The amount in credits; nil when it does not fit in `UInt64`, which no identity balance can cover.
    private var amountCredits: UInt64? {
        let (credits, overflow) = amountDuffs.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        return overflow ? nil : credits
    }

    /// "<why the pinned source could not pay>, so the source was changed to <new source>."
    private func changedNotice(replacing pinned: SendSource?, with replacement: SendSource) -> String? {
        guard let pinned,
              case .unavailable(let reason) = SendPairPolicy.decide(
                  source: pinned, destination: destination, facts: pairFacts) else { return nil }
        let name = replacement.title
        return String(localized: "\(reason.localizedMessage), so the source was changed to \(name).", comment: "Send › Enter amount: notice that the source was changed. First %@ = the reason the earlier source could not pay, second %@ = the name of the new source: Core, Shielded, Platform or Identity.")
    }

    /// A source operation: cancels the running operations, starts a fresh snapshot for `newSource`, reads its
    /// balance, then runs `work`. A newer source operation cancels it: that one owns the snapshot and what follows,
    /// so `work` ends at the first step that reports it was overtaken, and every later step starts nothing.
    private func readSource(_ newSource: SendSource, max: SourceFacts.Max? = nil, confirmRefusal: ConfirmRefusal? = nil,
                            then work: @escaping @MainActor () async -> Void) async {
        guard !isClosed else { return }
        sourceTask?.cancel()
        amountTask?.cancel()
        // Every read of a contact's source has the fee its minimum is checked against (AC-07), also when a pick
        // overtook the load that chose the starting source. A fee read for the first time decides the starting source
        // once more (`switchToIdentityShieldedIfDue`).
        let hadContactFee = contactFeeCredits != nil
        if readContactFee() != nil, !hadContactFee, awaitsContactSourceRead {
            Task { await self.switchToIdentityShieldedIfDue() }
        }
        // The next answer about the amount replaces a Max line set before this read; a Max planned on it sets its own.
        maxNoticeEndsWithNextAnswer = maxNotice != nil
        let newRoute = SendPairPolicy.decide(source: newSource, destination: destination, facts: pairFacts).route
        facts = SourceFacts(source: newSource, route: newRoute, max: max, confirmRefusal: confirmRefusal)
        let planner = maxPlanner
        fundingLimitRead?.cancel()
        fundingLimitRead = newRoute.map { route in Task { await planner.fundingLimit(route: route) } }
        // Feature 1's answer and Send's own Max reason were for the snapshot just replaced (AC-08, AC-17).
        contactPlanRefusal = nil
        contactMaxRefusal = nil
        let reading = Task {
            let balance = await balances.sourceBalance(of: newSource)
            guard !Task.isCancelled else { return }
            switch balance {
            case .known(let value): facts.balance = .known(value)
            case .held: facts.balance = .held
            case .unknown: facts.balance = .unknown
            }
            await work()
        }
        sourceTask = reading
        await reading.value
        // A read a newer source operation overtook leaves the event to that one.
        guard !reading.isCancelled else { return }
        rereadIfReadableMeanwhile()
    }

    /// An amount operation: cancels the running one (a Max plan it overtook is dropped) and runs `work`, which
    /// changes nothing once a newer operation cancelled it. Starts nothing when its caller was cancelled, and `work`
    /// never starts once a newer operation cancelled it first. A first tap's mark (`.planning`) is left alone: it
    /// lives until its plan lands, and only the holder ends it (an edit, another source, close). Returns false when it
    /// or its caller was overtaken, so the caller stops there.
    @discardableResult
    private func runAmountOperation(_ work: @escaping @MainActor () async -> Void) async -> Bool {
        guard !Task.isCancelled, !isClosed else { return false }
        amountTask?.cancel()
        let task = Task {
            guard !Task.isCancelled else { return }
            await work()
        }
        amountTask = task
        await task.value
        return !task.isCancelled && !Task.isCancelled
    }

    /// Opens the fee-failure dialog on the first `.feeFailed` of a streak; an answered estimate (balance, fee and
    /// funding all read; for Platform to Core, the SDK's answer about the amount, or no amount) ends the streak and
    /// closes it. An empty source never reaches `.feeFailed`.
    private func syncFeeFailureDialog() {
        if state == .feeFailed {
            guard !isFeeFailureStreakReported else { return }
            isFeeFailureStreakReported = true
            isFeeFailureDialogPresented = true
            DWLogger.log("External send: fee estimate failed, route \(route.map { "\($0)" } ?? "none")")
        } else if route?.isDecidedBySDKPreflight == true ? isSDKAnswered
                    : facts.knownBalance != nil && facts.knownFee != nil
                        && (facts.funding == .ok || facts.funding == .refused
                            || facts.funding == .waitsForEarlierPayment) {
            isFeeFailureStreakReported = false
            // The dialog closing on its own is no touch: a read it held the move for is asked again.
            if isFeeFailureDialogPresented, awaitsContactSourceRead {
                Task { await self.switchToIdentityShieldedIfDue() }
            }
            isFeeFailureDialogPresented = false
        }
    }

    /// Platform to Core: the SDK answered the amount on screen (accepted with its fee, or refused), or there is no
    /// amount to ask about.
    private var isSDKAnswered: Bool {
        if facts.fee == .noAmount, amountDuffs == 0 { return true }
        // A Max planned again that found nothing: its lookup's answer is the answer.
        if facts.max == .unplanned, maxNotice != nil { return true }
        switch facts.funding {
        case .ok: return facts.knownFee != nil
        case .refusedBySDK, .refused: return true
        case .pending, .unknown, .waitsForEarlierPayment: return false
        }
    }

    /// The text the field shows for `duffs` in the current unit.
    private func shownText(forDuffs duffs: UInt64) -> String {
        switch unit {
        case .dash: return typed(duffs.dashAmount, digits: 8)
        case .fiat: return converter.fiat(forDuffs: duffs).map { typed($0, digits: 2) } ?? ""
        }
    }

    /// A sync Send waited for ended, or the source on screen became unreadable: reads the source again, a Max on it
    /// planned again. Before the starting source is
    /// applied there is no source to read again: `load` reads it once it is. While Continue prepares the amount on
    /// screen, nothing re-plans it: `proceed` reads it once it returns. Gates that end together start one reread; a
    /// closed Send reads nothing (`readSource`).
    private func rereadWhenSyncEnds() {
        guard didLoad else { return }
        guard isStartingSourceSettled else {
            rereadsWhenStartingSourceSettles = true
            return
        }
        guard !isContinuing else {
            rereadsWhenContinueEnds = true
            return
        }
        guard !isSyncRereadPending else { return }
        isSyncRereadPending = true
        Task {
            self.isSyncRereadPending = false
            // Continue began after this reread was started: it waits for Continue, as above.
            guard !self.isContinuing else {
                self.rereadsWhenContinueEnds = true
                return
            }
            await self.rereadSource()
        }
    }

    /// Reads the current source's balance again, keeping the amount and its Max intent (`rereadIntent`): a Max,
    /// planned or being re-planned, is planned again on the new balance; a first tap it overtakes stays a first tap.
    /// A Max line goes once the SDK's answer about the amount that follows lands, as on the old Send
    /// (`PlatformWithdrawalAmountPolicy.amountAnswerClearsMaxNotice`: a check still running replaces nothing); a Max
    /// planned again sets its own.
    private func rereadSource() async {
        await readSource(source, max: rereadIntent, confirmRefusal: facts.confirmRefusal) {
            guard await self.replanMaxIfStillMax() else { return }
            await self.runEstimate()
        }
    }

    /// The Max request a reread of the same source carries on: only the holder ends it (an edit, another source,
    /// close), so a first tap stays a first tap and any other Max is planned again.
    private var rereadIntent: SourceFacts.Max? {
        switch facts.max {
        case .planned, .replanning, .unplanned: .replanning
        case .planning: .planning
        case nil: nil
        }
    }

    /// Re-plans Max after a balance read only while the amount is still the Max being re-planned, or a first tap a
    /// reread carried on: an amount typed during the read cleared it and is newer. Returns false when it was
    /// overtaken.
    private func replanMaxIfStillMax() async -> Bool {
        guard facts.max == .replanning || facts.max == .planning else { return true }
        return await replanMax()
    }

    /// Plans Max on a fresh source snapshot, whose fee is pending: the Identity Max is planned from the fee, so it is
    /// estimated first; the route planners read their own. Every plan after a balance read (a Max tap, a source pick,
    /// a refusal from Confirm, Try again, the end of a restore sync) goes through here. A drain Max is planned only
    /// while the chain is synced: before it nothing is asked, and the Max waits with its intent (`awaitsSync`, its fee
    /// and funding pending) until the sync plans it (`isChainSynced`). Returns false when it was overtaken or waits.
    private func replanMax() async -> Bool {
        if route == .coreToShielded, !isChainSynced {
            facts.awaitsSync = true
            return false
        }
        if source == .identity { guard await runEstimate() else { return false } }
        return await planMax()
    }

    /// Fills the Max amount: the route's planner, or the Identity rule. A Max that finds nothing never ends silently
    /// (AC-01b, AC-08): its reason shows (`maxNotice`), or, when nothing could be read, the fee failure. Over a typed
    /// amount a reason only says why, and the typed amount stays and is checked as typed; on an empty field, over an
    /// earlier Max planned again, or with nothing read, it is `.unplanned`: not sent, with Try again planning it again,
    /// until a plan lands or the amount is edited. For a contact, first plan or re-plan, the amount is cleared and the Max
    /// stays `.unplanned`, so Send says why (AC-06). A plan that a source change or an amount edit overtook while it
    /// ran is dropped: its amount is not for the route or the amount now on screen. Returns false when it was
    /// overtaken.
    @discardableResult
    private func planMax() async -> Bool {
        guard let route else { return true }
        // Nothing is planned from a source held after a transfer: the Max stays as it is (`.planning` for a first
        // Max), and the read when the hold ends (`rereadSource`) plans it.
        guard facts.balance != .held else { return true }
        return await runAmountOperation {
            if self.facts.max != .replanning { self.facts.max = .planning }
            self.maxNotice = nil
            self.maxPlanNotice = nil
            // With the DashPay reserve spent Max is off, and the reserve note says why, once (SCR-04 id-max-disabled):
            // no Max line, no Try again. An earlier Identity Max planned again, or a tap on an empty field, leaves the
            // field empty; a typed amount stays and follows its own state.
            if self.identityMaxResult == .disabledReserveSpent {
                if self.facts.max == .replanning || self.amountDuffs == 0 {
                    self.amountDuffs = 0
                    self.amountText = ""
                }
                self.facts.max = nil
                DWLogger.log("External send: no Identity Max, the DashPay reserve is spent")
                return
            }
            let planned: SendMaxPlanResult
            if self.source == .identity {
                planned = self.identityMax()
            } else if route.isDecidedBySDKPreflight {
                // The SDK's Max lookup, one SDK call at a time.
                let planner = self.maxPlanner
                let destination = self.destination
                guard let answer = await self.serializedSDKCall({
                    await planner.maxPlan(route: route, destination: destination, limit: .none)
                }) else { return }
                planned = answer
            } else {
                planned = await self.maxPlanner.maxPlan(
                    route: route, destination: self.destination, limit: await self.fundingLimit())
            }
            guard !Task.isCancelled else { return }
            // The one check of every source's Max against the route's minimum (Identity to Core's included).
            let result = LiveSendMaxPlanner.checkingMinimum(planned, route: route)
            let reason: String?
            switch result {
            case .planned(let plan) where plan.duffs > 0:
                self.maxPlanNotice = plan.notice
                self.amountDuffs = plan.duffs
                self.amountText = self.shownText(forDuffs: plan.duffs)
                self.facts.max = .planned(sweepCredits: plan.sweepCredits, sweepFeeCredits: plan.sweepFeeCredits)
                // A planned Max is a new amount: a refusal Continue could help was about the old one, whichever path
                // planned it (Try again, a re-read, a return to Send).
                if self.isContact { self.clearContinuableContactRefusal() }
                return
            // A Max of 0 duffs leaves nothing to send: it says why, as a Max that found nothing does.
            case .planned(let plan):
                reason = plan.notice ?? Self.balanceNotEnoughText
            case .unavailable(let why):
                reason = why
            }
            // A plan that found nothing may be a hold that started while it ran: the Max stays as it is, and the read
            // when the hold ends plans it.
            guard !(await self.isSourceHeldNow(ifRefused: true, after: "Max plan")), !Task.isCancelled else { return }
            self.maxNotice = reason
            if self.isContact {
                DWLogger.log("Contact payment Send: Max not planned, \(reason == nil ? "unread" : "with a reason")")
                // A contact's Max that finds no plan, first or again, stays a Max that is not sent, so Send says why;
                // no number is left on screen that no plan backs (AC-06).
                self.amountDuffs = 0
                self.amountText = ""
                self.facts.max = .unplanned
                return
            }
            let keepsTypedAmount = reason != nil && self.facts.max == .planning && self.amountDuffs > 0
            self.facts.max = keepsTypedAmount ? nil : .unplanned
            DWLogger.log("External send: no Max for route \(route), \(reason == nil ? "unread" : "with a reason")")
        }
    }

    /// The Identity Max (`AmountRules.identityMax`). A spent reserve is Max off, handled before (`planMax`).
    private func identityMax() -> SendMaxPlanResult {
        guard let nativeBalance, let fee else { return .unavailable(reason: nil) }
        switch AmountRules.identityMax(balanceCredits: nativeBalance, feeCredits: fee) {
        case .amount(let credits):
            return .planned(SendMaxPlan(duffs: AmountRules.dashValue(of: ExternalSendExecutor.identityMaxCredits(credits, route: route)), sweepCredits: nil))
        case .disabledReserveSpent:
            return .unavailable(reason: nil)
        }
    }

    /// The current source's funding limit, read once with it.
    /// The route's funding limit: read once per source, except an earlier Shielded spend still confirming, which is
    /// read again at every evaluation, so once it settles the ceiling applies.
    private func fundingLimit() async -> SendFundingLimit {
        let limit = await fundingLimitRead?.value ?? .none
        guard limit == .earlierSpendWaiting, let route else { return limit }
        let planner = maxPlanner
        let fresh = Task { await planner.fundingLimit(route: route) }
        fundingLimitRead = fresh
        return await fresh.value
    }

    /// Estimates the fee for the route and amount and asks whether the route's funding step can pay the amount; an
    /// unknown answer fails like the fee, with Try again. A planned Shielded Max shows its sweep plan's fee for the
    /// notes it spends, in duffs rounded up, as preparation does. An answer that a later operation has overtaken is
    /// dropped.
    /// With `reusingKnownFee`, a route whose fee ignores the amount keeps the fee it already has, without the state
    /// turning to estimating; a failed or running estimate is never reused. The funding check runs either way.
    @discardableResult
    private func runEstimate(reusingKnownFee: Bool = false) async -> Bool {
        guard let route else { return true }
        // A held source is not read: no fee, funding or feature 1 check runs from it until the hold ends.
        guard facts.balance != .held else { return true }
        return await runAmountOperation {
            let amount = self.amountDuffs
            let isMax = self.isMax
            if route.isDecidedBySDKPreflight {
                await self.askSDK(route: route, amount: amount, isMax: isMax, isTyping: reusingKnownFee)
                return
            }
            let reused = reusingKnownFee && route.hasAmountIndependentFee ? self.facts.knownFee : nil
            if reused == nil { self.facts.fee = .pending }
            self.facts.funding = .pending
            // An earlier amount's or source's answer from feature 1 is not this one's (AC-08).
            self.contactPlanRefusal = nil
            let result: SendFeeEstimate
            if case .planned(_, let sweepFee?) = self.facts.max {
                result = .fee(ExternalSendFeeEstimator.duffs(sweepFee))
            } else if let reused {
                result = .fee(reused)
            } else {
                result = await self.feeEstimator.estimate(route: route, amount: amount)
            }
            let estimatedFee: UInt64? = switch result {
            case .fee(let value, _): value
            case .unavailable: nil
            }
            let fundable = await self.maxPlanner.canFund(
                route: route, amount: amount, fee: estimatedFee, isMax: isMax, limit: await self.fundingLimit())
            guard !Task.isCancelled else { return }
            // A failed estimate or a refused funding may be a hold that started while they ran: nothing of them is
            // shown for a source held now.
            let refused = estimatedFee == nil || SourceFacts.Funding(fundable) != .ok
            guard !(await self.isSourceHeldNow(ifRefused: refused, after: "estimate")), !Task.isCancelled else {
                return
            }
            if self.isContact {
                // The fee shows; the funding stays pending, and Continue off, until feature 1 answered for this amount.
                // A fee that could not be read stays pending until the answer below: the fee failure is the
                // operation's last word, after the hold is read again, never shown for an amount a newer one replaced.
                if let estimatedFee { self.facts.fee = .known(estimatedFee) }
                await self.checkContactSource(
                    route: route, amount: amount, isMax: isMax || self.facts.max == .unplanned)
                guard !Task.isCancelled else { return }
                // Any Max with no plan is a refusal, whatever feature 1's check answered (nothing found, or no plan);
                // so is the estimate's own refusal, which a hold that began during the check may have caused too.
                let refusedAfterCheck = refused || self.contactPlanRefusal != nil || self.contactMaxRefusal != nil
                    || self.facts.max == .unplanned
                guard !(await self.isSourceHeldNow(ifRefused: refusedAfterCheck, after: "feature 1's check")),
                      !Task.isCancelled else { return }
            }
            // One mutation: no state in between reads the new verdict with the old fee.
            var answered = self.facts
            answered.funding = SourceFacts.Funding(fundable)
            // A completed read that no longer waits settles the earlier payment the last Continue waited for; an
            // unreadable one hides nothing.
            if answered.confirmRefusal?.clearsWithEarlierSpendRecords == true {
                switch answered.funding {
                case .ok, .refused, .refusedBySDK: answered.confirmRefusal = nil
                case .pending, .unknown, .waitsForEarlierPayment: break
                }
            }
            if case .aboveShieldedCeiling(let ceiling) = fundable {
                answered.aboveShieldedCeiling = ceiling
            } else {
                answered.aboveShieldedCeiling = nil
            }
            switch result {
            case .fee(let value, _): answered.fee = .known(value)
            case .unavailable: answered.fee = .failed
            }
            if self.maxNoticeEndsWithNextAnswer { self.maxNotice = nil }
            self.facts = answered
        }
    }

    /// Reads the hold of a shielded source again after one of its plans or estimates failed or refused: a hold that
    /// started while it ran makes the source not read, with no fee failure, refusal or refused amount from it, and the
    /// read when the hold ends estimates again. Returns true when the source is held now; false at once when nothing
    /// was `refused`. `step` names the check for the log.
    private func isSourceHeldNow(ifRefused refused: Bool, after step: String) async -> Bool {
        guard refused else { return false }
        switch source {
        case .shielded, .identityShielded:
            guard await balances.sourceBalance(of: source) == .held, !Task.isCancelled else { return false }
            DWLogger.log("External send: \(source) held after the \(step), not read until the hold ends")
            contactPlanRefusal = nil
            contactMaxRefusal = nil
            facts.balance = .held
            // The hold may have ended while it was read: that event, kept meanwhile, is answered now.
            rereadIfReadableMeanwhile()
            return true
        case .core, .platform, .identity:
            return false
        }
    }

    /// Feature 1's answer for the amount from the contact payment's source, read with every new amount (AC-08); a Max,
    /// planned or not, is asked as the sweep. For a Max with no plan and no reason from feature 1 it also sets Send's
    /// own Max reason (`contactMaxRefusal`, AC-17), and clears it on every other answer; a check a newer amount
    /// cancelled leaves it, and `sendMaxRefusal` no longer shows it once the amount is no Max with no plan.
    private func checkContactSource(route: SendRoute, amount: UInt64, isMax: Bool) async {
        guard isContact, amount > 0 || isMax else {
            contactPlanRefusal = nil
            contactMaxRefusal = nil
            return
        }
        let (credits, overflow) = amount.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        let refusal = await contactPlanChecks.refusal(
            route: route, amount: isMax ? .sweepAll : .exact(overflow ? .max : credits))
        guard !Task.isCancelled else { return }
        contactPlanRefusal = refusal
        // A Max with no plan and no reason from feature 1: a payment not active on this network says so, with no
        // retry, instead of a fee failure whose Try again cannot help (AC-17).
        guard facts.max == .unplanned, refusal == nil else {
            contactMaxRefusal = nil
            return
        }
        let maxRefusal = await contactPlanChecks.maxRefusal(route: route)
        guard !Task.isCancelled else { return }
        contactMaxRefusal = maxRefusal
    }
}

extension SendAmountViewModel {
    /// Platform to Core: one SDK preflight of the exact amount gives both the fee and the verdict, kept whole with its
    /// reason and range. Nothing is asked for no amount (the SDK refuses zero). While typing (`isTyping`) the last
    /// known fee keeps the state, so it does not turn to estimating per keystroke (Continue is off), and the SDK is asked once
    /// typing settles (`typingDebounce`). One SDK call runs at a time (`serializedSDKCall`), as the old Send's
    /// `PlatformWithdrawalAmountChecker` does.
    fileprivate func askSDK(route: SendRoute, amount: UInt64, isMax: Bool, isTyping: Bool) async {
        // An earlier Max that could not be planned again is never sent: nothing to ask about it.
        guard facts.max != .unplanned else { return }
        if amount == 0, !isMax {
            facts.fee = .noAmount
            facts.funding = .pending
            return
        }
        if !(isTyping && facts.knownFee != nil) { facts.fee = .pending }
        facts.funding = .pending
        if isTyping {
            try? await Task.sleep(for: typingDebounce)
            guard !Task.isCancelled else { return }
        }
        let planner = maxPlanner
        guard let answer = await serializedSDKCall({
            await planner.canFund(route: route, amount: amount, fee: nil, isMax: isMax, limit: .none)
        }) else { return }
        // One mutation: no state in between reads the new verdict with the old fee.
        var answered = facts
        answered.funding = SourceFacts.Funding(answer)
        switch answer {
        // A withdrawal always pays a transition fee: an accepted answer without one is no answer, as at preparation.
        case .withdrawal(let check) where check.canWithdraw && check.estimatedFeeCredits > 0:
            answered.fee = preparationFailed ? .failed : .known(ExternalSendFeeEstimator.duffs(check.estimatedFeeCredits))
        case .withdrawal(let check) where check.canWithdraw:
            answered.funding = .unknown
            answered.fee = .failed
        case .withdrawal:
            answered.fee = .noAmount
        case .unknown, .notChecked, .fundable, .notFundable, .aboveShieldedCeiling, .earlierPaymentPending:
            answered.fee = .failed
        }
        if maxNoticeEndsWithNextAnswer { maxNotice = nil }
        facts = answered
    }

    /// Runs one Platform to Core SDK call after the previous one has ended: the preflight is a network query that
    /// cannot be cancelled once started. nil when the caller was cancelled before or during it (its answer is dropped).
    fileprivate func serializedSDKCall<T: Sendable>(_ work: @escaping @MainActor () async -> T) async -> T? {
        queuedSDKCalls += 1
        _ = await sdkCall?.value
        queuedSDKCalls -= 1
        guard !Task.isCancelled else { return nil }
        let call = Task { await work() }
        sdkCall = Task { _ = await call.value }
        let answer = await call.value
        return Task.isCancelled ? nil : answer
    }
}

private extension SendPairDecision {
    var route: SendRoute? {
        if case .route(let route) = self { return route }
        return nil
    }
}
