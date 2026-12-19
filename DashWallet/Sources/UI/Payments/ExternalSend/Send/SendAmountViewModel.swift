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

    init(route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64? = nil) {
        self.route = route
        self.destination = destination
        self.amount = amount
        self.isMax = isMax
        self.sweepCredits = sweepCredits
    }

    /// A shielded payment to a DashPay contact.
    var isContactPayment: Bool {
        if case .dashPayContact = destination.type { return true }
        return false
    }
}

/// A route's Max: in duffs whatever the source's own unit, and for a Shielded source the sweep plan's exact
/// credits, which need not be whole duffs.
struct SendMaxPlan: Equatable {
    let duffs: UInt64
    let sweepCredits: UInt64?
}

/// The Max for one route; nil when it cannot be planned.
protocol SendMaxPlanning {
    func maxPlan(route: SendRoute) async -> SendMaxPlan?
    /// The route's funding step (`PlatformSendFundingChecking.fundingCheck`); `fee` is the estimate, nil when unknown,
    /// and `isMax` exempts a Max the seam sizes itself, as preparation does.
    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool) async -> SendFundingCheck
}

/// DASH and local currency, as the Send screen and Select source show them. Every answer is nil without a rate.
protocol SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal?
    /// Duffs for a local-currency amount, rounded down.
    func duffs(forFiat fiat: Decimal) -> UInt64?
    /// The local-currency value of `duffs`, formatted for display.
    func fiatText(forDuffs duffs: UInt64) -> String?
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
}

/// Today's per-route Max of the old Send, asked once per route: the fee-aware Core maximum, the Core drain
/// preview, the Platform planners the internal transfer shares. Platform to Platform is the credits of the account the
/// transfer pays from, less the fee reserve, as preparation checks it. Platform to an Identity is the most the
/// top-up's input planning can fund (`PlatformPaymentIdentityFundingPolicy.maxFundableDuffs`). A Shielded source's Max
/// is the SDK's sweep plan for the route's spend (a withdrawal's capped at Platform's largest withdrawal), which
/// Continue plans again for exactly those credits. The other route the old Send has no Max for (Core to an Identity)
/// sends exactly the amount, so its Max is the source balance less the Send screen's fee estimate.
/// The Identity source's Max is the ViewModel's (`AmountRules.identityMax`).
struct LiveSendMaxPlanner: SendMaxPlanning {
    private let fees: SendFeeEstimating
    private let balances: ExternalSendBalanceReading
    private let fundingCandidates: PlatformFundingCandidatesReading
    private let platformFunding: PlatformSendFundingChecking
    private let shieldedPlans: ShieldedSpendPlanning

    nonisolated init(fees: SendFeeEstimating = ExternalSendFeeEstimator(),
                     balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
                     fundingCandidates: PlatformFundingCandidatesReading = LivePlatformFundingCandidates(),
                     platformFunding: PlatformSendFundingChecking = LivePlatformSendFunding(),
                     shieldedPlans: ShieldedSpendPlanning = LiveShieldedSpendPlanner()) {
        self.fees = fees
        self.balances = balances
        self.fundingCandidates = fundingCandidates
        self.platformFunding = platformFunding
        self.shieldedPlans = shieldedPlans
    }

    func maxPlan(route: SendRoute) async -> SendMaxPlan? {
        switch route {
        // A contact's Max is the sweep of the paying account: Shielded's or the active identity's (AC-06).
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded, .shieldedToIdentity, .shieldedToContact,
             .identityShieldedToContact:
            return await sweepPlan(route)
        default:
            return await maxDuffs(route: route).map { SendMaxPlan(duffs: $0, sweepCredits: nil) }
        }
    }

    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool) async -> SendFundingCheck {
        await platformFunding.fundingCheck(route: route, amountDuffs: amount, feeDuffs: fee, isMax: isMax)
    }

    private func maxDuffs(route: SendRoute) async -> UInt64? {
        switch route {
        case .coreToCore:
            return await MainActor.run { SwiftDashSDKWalletState.shared.feeAwareMaxSendable() }
        case .coreToShielded:
            return await coreDrainMax()
        case .platformToPlatform, .platformToShielded, .platformToCore:
            return await platformMax(route)
        case .platformToIdentity:
            return await fundingCandidates.fundingCandidates().map {
                PlatformPaymentIdentityFundingPolicy.maxFundableDuffs(candidates: $0)
            }
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded, .shieldedToIdentity, .identityToCore,
             .identityToPlatform, .identityToIdentity, .identityToShielded, .shieldedToContact,
             .identityShieldedToContact:
            return nil
        case .coreToIdentity:
            return await balanceLessFee(route)
        }
    }

    /// `nil` when the balance or the fee cannot be read; 0 when the fee takes the whole balance.
    private func balanceLessFee(_ route: SendRoute) async -> UInt64? {
        guard let balance = await balances.spendableBalance(of: route.source),
              case .fee(let fee, _) = await fees.estimate(route: route, amount: balance) else { return nil }
        return balance > fee ? balance - fee : 0
    }

    private func platformMax(_ route: SendRoute) async -> UInt64? {
        let coordinator = PlatformAddressSyncCoordinator.shared
        switch route {
        case .platformToPlatform:
            return await platformFunding.transferAccountCredits().map {
                TransferSpendAmountPolicy.spendableCredits(
                    balanceCredits: $0, feeReserveCredits: SendViewModel.platformTransferFeeReserveCredits) / 1000
            }
        case .platformToShielded:
            guard let preflight = try? await coordinator.preflightShield() else { return nil }
            return PlatformShieldAmountPolicy.maximumDuffs(capacity: PlatformShieldCapacity(preflight))
        default:
            guard let preflight = try? await coordinator.preflightWithdrawal() else { return nil }
            return preflight.canWithdraw ? preflight.netWithdrawable / 1000 : 0
        }
    }

    /// The same one-shot quote the controller's `refresh` takes, without its recovery states: a Max transfer
    /// still pending is for the old Send's Resume to finish, so there is no amount to plan.
    @MainActor
    private func coreDrainMax() async -> UInt64? {
        do {
            let context = try CoreShieldedDrainService.currentContext()
            let service = CoreShieldedDrainService()
            guard try service.store.load(context) == nil else { return nil }
            let quote = try await service.manager(for: context).shieldedWalletDrainPreview(walletId: context.walletId)
            let estimate = CoreShieldedDrainMaxController.estimate(from: quote, insufficientFundsMessage: { "" })
            return estimate.isConfirmable ? (estimate.amountDuffs ?? 0) : 0
        } catch {
            return nil
        }
    }

    /// nil when the notes cannot pay a sweep's fee or the plan cannot be read.
    private func sweepPlan(_ route: SendRoute) async -> SendMaxPlan? {
        guard let plan = try? await shieldedPlans.plan(route: route, amount: .sweepAll) else { return nil }
        return SendMaxPlan(
            duffs: plan.amountCredits / PlatformPaymentIdentityFundingPolicy.creditsPerDuff,
            sweepCredits: plan.amountCredits)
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
            _ = try await LiveShieldedSpendPlanner().plan(route: route, amount: .sweepAll)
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
        case .coreToCore, .coreToShielded, .coreToIdentity, .shieldedToCore, .shieldedToShielded, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity, .identityToShielded:
            return nil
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
        /// A Core top-up of an Identity below the SDK's minimum (`DWIdentityRegistrationCoordinator`).
        case belowMinimum
        /// Identity Shielded's balance, or a contact payment's Shielded balance, is not read yet (syncing or
        /// unknown), or the source is held after a transfer on any route: nothing can be paid until it is read, and
        /// it is not a failure to show. It is read again once it can be.
        case sourceNotRead
        case ready
    }

    /// What Send knows about the source; `state` and Continue derive from it.
    @Published private(set) var facts = SourceFacts(source: .core, route: nil) {
        didSet { syncFeeFailureDialog() }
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
    /// Continue's handler is still running (it authenticates and prepares the send).
    @Published private var isContinuing = false
    /// A restored wallet's first sync is still running (`WalletSendService.isBlockedByInitialRestoreSync`).
    /// The source balance is read again when it ends: funds the sync restored count without a new pick.
    @Published private var isInitialRestoreSyncRunning = false {
        didSet {
            guard oldValue, !isInitialRestoreSyncRunning, didLoad else { return }
            // Before the starting source is applied there is no source to read again: `load` reads it once it is.
            guard isStartingSourceSettled else {
                rereadsWhenStartingSourceSettles = true
                return
            }
            Task { await self.rereadSource() }
        }
    }
    private var initialRestoreSyncCancellable: AnyCancellable?
    private var sourceReadableCancellable: AnyCancellable?
    private let initialRestoreSyncNow: () -> Bool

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
    private let ownShieldedAddress: OwnShieldedAddressReading
    /// The smallest transfer fee in credits (`estimateShieldedFee(.transfer, 2)`), for a contact payment.
    private let contactSmallestFee: @MainActor () -> UInt64?
    private let contactPlanChecks: ContactSourcePlanChecking
    /// The smallest transfer fee read when Send opened for a contact; nil when it could not be read (OD-38).
    private var contactFeeCredits: UInt64?
    /// Feature 1's refusal of the amount from the contact payment's source, Shielded or Identity Shielded (AC-08):
    /// set by every contact check of an amount, cleared when the source is read again.
    @Published private var contactPlanRefusal: String?
    /// Continue's refusal for a contact, reported after the PIN: when Continue can help, shown until a new amount,
    /// a planned Max, a source, the next Continue or a return to Send; for the rest of this screen when it cannot.
    @Published private var contactContinueRefusal: ContactPrepareRefusal? {
        didSet { updatePayViaCore() }
    }
    /// «Pay via Core» is offered under the refusal: only on Continue's «has not published», and only while the
    /// contact's Core payment channel works, read when the refusal is set and again on every contact list change
    /// (pay-contact-from-profile AC-06).
    @Published private(set) var isPayViaCoreVisible = false
    /// Called with the DASH amount Send shows (nil after Max) when the payer taps «Pay via Core»; only while
    /// `isPayViaCoreVisible`.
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
    private var pairFacts = SendPairFacts(ownIdentityID: nil)
    /// `load` has run: the screen's `.task` runs again whenever the view reappears, and that must not reset a picked
    /// source or a typed amount.
    private var didLoad = false
    /// `load` has applied the starting source, or a pick overtook it.
    private var isStartingSourceSettled = false
    /// The restore sync ended before the starting source was settled.
    private var rereadsWhenStartingSourceSettles = false
    /// Sources that turned readable when Send could not answer at once: while a read ran, before the starting source
    /// was settled, or while another source was on screen. Each is kept until Send answers it: when that source is
    /// on screen and not read, after a read of it ends, after `load`, or once Send marks it held.
    private var readableDuringRead: Set<SendSource> = []
    /// The source operation running: the read of a source's balance and what follows it. A newer source operation
    /// cancels it, and a cancelled one changes nothing.
    private var sourceTask: Task<Void, Never>?
    /// The amount operation running: an estimate or a Max plan. A newer one or a source operation cancels it, and a
    /// cancelled one changes nothing.
    private var amountTask: Task<Void, Never>?

    init(destination: Destination, pinnedSource: SendSource?, recipient: IdentityRecipient? = nil,
         balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
         feeEstimator: SendFeeEstimating = ExternalSendFeeEstimator(),
         maxPlanner: SendMaxPlanning = LiveSendMaxPlanner(),
         converter: SendAmountConverting = LiveSendAmountConverter(),
         currentIdentity: CurrentIdentityReading = WalletCurrentIdentityReader(),
         ownShieldedAddress: OwnShieldedAddressReading = WalletOwnShieldedAddressReader(),
         initialRestoreSync: AnyPublisher<Bool, Never> = WalletSendService.coreSpendBlockedByInitialRestoreSync,
         initialRestoreSyncNow: @escaping () -> Bool = { WalletSendService.isCoreSpendBlockedByInitialRestoreSync },
         decimalSeparator: String = Locale.current.decimalSeparator ?? ".",
         contactSmallestFee: @escaping @MainActor () -> UInt64? = { IdentityShieldedTransferPlanner.liveSmallestFee() },
         contactPlanChecks: ContactSourcePlanChecking = LiveContactSourcePlanChecks(),
         sourceBecameReadable: AnyPublisher<SendSource, Never>? = nil,
         contacts: EstablishedContactChecking = LiveEstablishedContacts(),
         contactsChanged: AnyPublisher<Void, Never>? = nil,
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.destination = destination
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
        self.ownShieldedAddress = ownShieldedAddress
        self.initialRestoreSyncNow = initialRestoreSyncNow
        initialRestoreSyncCancellable = initialRestoreSync
            .sink { [weak self] in self?.isInitialRestoreSyncRunning = $0 }
        // nil: the live coordinator's, read here on the main actor.
        sourceReadableCancellable = (sourceBecameReadable ?? Self.liveSourceBecameReadable)
            .sink { [weak self] in self?.sourceBecameReadable($0) }
        contactsChangedCancellable = (contactsChanged ?? Self.liveContactsChanged)
            .sink { [weak self] in self?.updatePayViaCore() }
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

    /// The payer's «Pay via Core»: hands on the DASH amount Send shows, none after Max, so Core works out its own.
    func payViaCore() {
        guard isPayViaCoreVisible else { return }
        let duffs: UInt64? = isMaxAmount ? nil : amountDuffs
        log("Contact payment Send: Pay via Core tapped, \(duffs == nil ? "Max" : "amount") carried")
        onPayViaCore?(duffs)
    }

    /// A balance Send could not read became readable: the source on screen is read again, its amount kept (SCR-04
    /// «source not read»). The event comes once per turn, so one Send cannot answer now (a read runs, the starting
    /// source is not settled, the event is another source's, or the source is not «not read») is kept until Send
    /// answers it (`rereadIfReadableMeanwhile`).
    private func sourceBecameReadable(_ readable: SendSource) {
        guard didLoad else { return }
        guard isStartingSourceSettled, readable == source, state == .sourceNotRead else {
            readableDuringRead.insert(readable)
            return
        }
        Task { await self.rereadSource() }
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
        case .coreAddress: return String(localized: "Core address", comment: "External send")
        case .shieldedAddress: return String(localized: "Shielded address", comment: "External send")
        case .platformAddress: return String(localized: "Platform address", comment: "External send")
        case .identityID: return String(localized: "Identity", comment: "External send")
        case .paymentRequest: return String(localized: "Payment request", comment: "External send")
        case .dashPayContact: return String(localized: "Contact", comment: "External send")
        }
    }

    /// The address with its first six and last five characters; a payment request names its host.
    var shortAddress: String { Self.shortAddress(of: destination) }
    /// The To card's line under its title: a contact's «@username», so the name and the username each get the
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
    /// on the last read. A Max tap whose plan has not landed is not one yet.
    private var isMaxAmount: Bool {
        isMax || facts.max == .replanning || facts.max == .unplanned
    }

    var sourceTitle: String { Self.title(of: source) }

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

    /// The To row's name for an Identity ID: "Your identity" or the username; nil falls back to the short ID.
    var recipientName: String? { recipient.flatMap(Self.recipientName(for:)) }

    /// The top-up note when the money goes to the Current identity (AC-12b).

    private var identityMaxResult: AmountRules.MaxResult? {
        guard source == .identity, !isAmountLocked, let nativeBalance, let fee else { return nil }
        return AmountRules.identityMax(balanceCredits: nativeBalance, feeCredits: fee)
    }

    /// Next to Max on the Identity source: why Max is off (AC-09).
    var reserveNote: String? {
        guard case .disabledReserveSpent = identityMaxResult else { return nil }
        return String(
            localized: "Everything above the DashPay reserve is already spent, so Max is off. You can still type an amount.",
            comment: "External send")
    }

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
        isAmountLocked ? String(localized: "The amount is set by the payment request.", comment: "External send") : nil
    }

    /// Under the amount: why it cannot continue.
    var amountErrorMessage: String? {
        if let refusalMessage { return refusalMessage }
        switch state {
        case .notEnough:
            return String(localized: "Balance not enough", comment: "External send")
        case .belowMinimum:
            return String(localized: "The minimum amount you can send is \(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs().formattedDashAmount)", comment: "External send")
        case .feeFailed:
            // The dialog says it once per failure streak; while the failure lasts, Send keeps saying it, with Retry.
            return isFeeFailureDialogPresented ? nil : Self.feeFailureHeading
        case .amountEmpty, .estimating, .sourceNotRead, .ready:
            return nil
        }
    }

    /// A refusal's message, which wins over the state's own; the one action under it is `isFeeRetryOffered`'s rule.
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
        if case .planned(let planned?) = facts.max {
            credits = planned
        } else {
            let (value, overflow) = amountDuffs.multipliedReportingOverflow(
                by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
            credits = overflow ? .max : value
        }
        guard credits > 0, !ContactPaymentMinimum.passes(amountCredits: credits, feeCredits: fee) else { return nil }
        return ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: fee)
    }

    /// From `facts` and the amount alone. A balance, fee or funding check that could not be read offers Try again;
    /// an unknown balance is never taken for too little.
    var state: State {
        if facts.balance == .loading { return .estimating }
        if facts.balance == .held { return .sourceNotRead }
        if source == .identityShielded || (source == .shielded && isContact), facts.balance == .unknown {
            return .sourceNotRead
        }
        // An empty source is not enough before any fee answer: a pool-sized fee cannot even be estimated without coins.
        if facts.balance == .known(0) { return .notEnough }
        if facts.fee == .pending { return .estimating }
        // An unreadable balance is a failure before any amount is typed, so its error and Try again show at once.
        if facts.fee == .failed || facts.funding == .unknown || facts.balance == .unknown { return .feeFailed }
        // A contact's Max that could not be planned: a reason when there is one (not a fee failure): feature 1's,
        // Send's own not-active reason, or a Continue refusal that cannot continue; otherwise the fee failure with
        // Try again.
        // Checked before an empty amount, which such a Max leaves (AC-06, AC-08, AC-17).
        if isContact, facts.max == .unplanned {
            if facts.funding == .pending { return .estimating }
            let explained = contactPlanRefusal != nil || sendMaxRefusal != nil
                || contactContinueRefusal?.canContinue == false
            return explained ? .notEnough : .feeFailed
        }
        if amountDuffs == 0 { return .amountEmpty }
        if facts.max == .unplanned { return .feeFailed }
        if route == .coreToIdentity, amountDuffs < ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs() {
            return .belowMinimum
        }
        if isMax { return facts.funding == .refused ? .notEnough : .ready }
        return isAffordable && !facts.confirmRefusedAmount ? .ready : .notEnough
    }

    /// The Core source cannot send during a restored wallet's first sync; the other sources can.
    var isBlockedBySync: Bool { source == .core && isInitialRestoreSyncRunning }

    /// A Max plan is running: its amount is not in yet.
    var isPlanningMax: Bool { facts.max == .planning || facts.max == .replanning }

    /// Off while the funding check of the amount is pending, even with a known fee.
    var isContinueEnabled: Bool {
        state == .ready && facts.funding != .pending && !isContinuing && !isBlockedBySync && !isPlanningMax
            && contactMinimumMessage == nil && contactPlanRefusal == nil && sendMaxRefusal == nil
            && contactContinueRefusal?.canContinue ?? true
    }
    var isContinueLoading: Bool { state == .estimating || isContinuing }
    /// Off while a Max plan runs, so a second tap cannot start a plan that races the first one.
    /// Off while Continue prepares: Confirm opens for the amount that was on screen when Continue was tapped.
    var isMaxEnabled: Bool {
        !isAmountLocked && !isContinuing && !isPlanningMax && state != .estimating && state != .feeFailed
            && state != .sourceNotRead
            && identityMaxResult != .disabledReserveSpent
    }

    // MARK: - Actions

    /// The linked amount is filled before the first await, in the unit on screen then, and the starting source is
    /// applied only when the user picked none while the reads ran: input made during loading is newer and stays.
    func load() async {
        guard !didLoad else { return }
        didLoad = true
        if let linked = destination.amountDuffs {
            amountDuffs = linked
            amountText = shownText(forDuffs: linked)
        }
        // A source operation: a source picked while the balances are read cancels it, and the pick stays.
        sourceTask?.cancel()
        let reading = Task {
            pairFacts = SendPairFacts(
                ownIdentityID: await currentIdentity.currentIdentity()?.id,
                ownShieldedRaw43: await ownShieldedAddress.ownShieldedAddress())
            let core = await balances.spendableBalance(of: .core)
            let shielded = await balances.spendableBalance(of: .shielded)
            let platform = await balances.spendableBalance(of: .platform)
            let contactStart = isContact ? await contactStartingSource() : nil
            guard !Task.isCancelled else { return }
            let starting = contactStart ?? SendPairPolicy.startingSource(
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
    }

    /// A contact's starting source, decided once (AC-05, OD-04, OD-29): Identity Shielded when the policy lets it pay
    /// (a Current identity is read) and its balance is read and more than the smallest transfer fee, otherwise
    /// Shielded, also when neither is read.
    /// Logged only when `load` will use it: a pick that cancelled the load has the screen.
    private func contactStartingSource() async -> StartingSource {
        let identityShielded = await balances.spendableBalance(of: .identityShielded)
        let fee = contactSmallestFee()
        contactFeeCredits = fee
        let identityCredits = identityShielded.map {
            $0.multipliedReportingOverflow(by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        }
        // Whether Identity Shielded can pay at all is the policy's answer, as for every other reader of a source.
        let identityShieldedPays = SendPairPolicy.decide(
            source: .identityShielded, destination: destination, facts: pairFacts).route != nil
        if identityShieldedPays, let identityCredits, !identityCredits.overflow, let fee,
           identityCredits.partialValue > fee {
            if !Task.isCancelled { DWLogger.log("Contact payment Send: starts on identityShielded") }
            return StartingSource(source: .identityShielded, sourceChanged: false)
        }
        let reason = !identityShieldedPays ? "identityShielded does not pay this contact"
            : identityCredits == nil ? "identityShielded not read"
            : fee == nil ? "transfer fee not read" : "identityShielded not above the transfer fee"
        if !Task.isCancelled { DWLogger.log("Contact payment Send: starts on shielded, \(reason)") }
        return StartingSource(source: .shielded, sourceChanged: false)
    }

    func setUnit(_ newUnit: InternalTransferUnit) {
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
        guard !isAmountLocked, !isContinuing else { return }
        clearContinuableContactRefusal()
        let value = amountValue(of: text)
        amountText = text
        facts.max = nil
        facts.confirmRefusedAmount = false
        switch unit {
        case .dash: amountDuffs = Self.duffs(of: value) ?? 0
        case .fiat: amountDuffs = value > 0 ? (converter.duffs(forFiat: value) ?? 0) : 0
        }
        await runEstimate(reusingKnownFee: true)
    }

    /// The keypad's next text. A longer text that needs more decimals than the unit has is refused; a shorter
    /// one always passes, so a unit switch cannot lock the field.
    func keypadInput(_ text: String) async {
        guard text.count < amountText.count || fitsPrecision(text) else { return }
        await setAmountText(text)
    }

    /// Reads the source balance again first, as Try again does, so the Max plan and the balance it is checked
    /// against come from one read.
    /// A source picked while it runs overtakes it, so no Max plan of the earlier source lands; an amount typed during
    /// the read clears the tap (`setAmountText`), and that newer amount stays. A tap on an amount that already is a
    /// Max plans it again (`.replanning`), so a plan that finds nothing keeps it a Max that is not sent (`.unplanned`).
    func tapMax() async {
        guard isMaxEnabled else { return }
        // A Max is a new amount: a refusal Continue could help was about the old one.
        clearContinuableContactRefusal()
        let intent: SourceFacts.Max = isMaxAmount ? .replanning : .planning
        await readSource(source, max: intent) {
            if self.facts.max == intent { guard await self.replanMax() else { return } }
            await self.runEstimate()
        }
    }

    func pickSource(_ newSource: SendSource) async {
        guard case .route = SendPairPolicy.decide(source: newSource, destination: destination, facts: pairFacts) else {
            return
        }
        sourceChangedNotice = nil
        clearContinuableContactRefusal()
        await readSource(newSource, max: isMaxAmount ? .replanning : nil) {
            guard await self.replanMaxIfStillMax() else { return }
            await self.runEstimate()
        }
    }

    /// Confirm found the balance no longer covers the binding fee: read the balance again, plan a Max amount
    /// again and estimate once more. A typed amount stays not enough until it or the source changes.
    func confirmReportedNotEnough() async {
        let wasMax = isMaxAmount
        await readSource(source, max: wasMax ? .replanning : nil, confirmRefusedAmount: !wasMax) {
            // A typed amount was marked refused when the read began; an amount typed during the read cleared it.
            let isStillMax = self.facts.max == .replanning
            guard await self.replanMaxIfStillMax() else { return }
            if isStillMax { self.facts.confirmRefusedAmount = !self.isMax }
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

    /// Continue for a contact was refused after the PIN: the refusal shows on the error line, with the contact, the
    /// source and the amount kept (AC-06, AC-07, AC-20).
    func confirmReportedContactRefusal(_ refusal: ContactPrepareRefusal) {
        contactContinueRefusal = refusal
    }

    private func clearContinuableContactRefusal() {
        if contactContinueRefusal?.canContinue == true { contactContinueRefusal = nil }
    }

    /// The send was refused for the restore sync: reads the gate again, as the refusal can come before its sync state
    /// change reaches Send.
    func confirmReportedRestoreSync() {
        isInitialRestoreSyncRunning = initialRestoreSyncNow()
    }

    /// Confirm could not read the binding fee or the balance: Send shows that the fee could not be calculated, and
    /// Try again estimates anew.
    func confirmReportedFeeFailure() {
        facts.fee = .failed
    }

    /// The dialog's Try again: closes it, reads the balance again and estimates anew: the last read may be stale,
    /// not only failed. A Max is planned again on the new balance. A failure of this retry stays in the streak, so
    /// the dialog does not reopen for it.
    func retryFee() async {
        isFeeFailureDialogPresented = false
        await rereadSource()
    }

    /// Send offers Try again under the amount while the fee or balance cannot be read and the dialog is closed, unless
    /// the line already carries another way on: «Pay via Core», or a refusal the next Continue cannot clear (Max, the
    /// contact minimum, a plan refusal, a contact who cannot be paid), which a new amount or source answers. A Continue
    /// refusal that the next Continue may clear keeps Try again under it, since Continue waits for the fee: a failed
    /// read never leaves the holder without a way to read again (AC-01b; SCR-04: one action under the message).
    var isFeeRetryOffered: Bool {
        guard state == .feeFailed, !isFeeFailureDialogPresented, !isPayViaCoreVisible else { return false }
        if let refusal = contactContinueRefusal { return refusal.canContinue }
        return refusalMessage == nil
    }

    /// The dialog's Close: the dialog stays closed for the rest of the failure streak.
    func dismissFeeFailureDialog() {
        isFeeFailureDialogPresented = false
    }

    func proceed() async {
        guard isContinueEnabled, let route else { return }
        // A refusal Continue could help belongs to the last Continue; a later return to Send shows only its own.
        clearContinuableContactRefusal()
        isContinuing = true
        defer { isContinuing = false }
        var sweepCredits: UInt64?
        if case .planned(let credits) = facts.max { sweepCredits = credits }
        await onContinue?(SendAmountRequest(route: route, destination: destination, amount: amountDuffs, isMax: isMax,
                                            sweepCredits: sweepCredits))
    }

    #if DEBUG
    /// Lets a SwiftUI preview show a state without the balance, estimate and Max readers.
    func setPreview(source: SendSource, balanceDuffs: UInt64?, unit: InternalTransferUnit = .dash,
                    amountText: String, amountDuffs: UInt64, fee: UInt64?, isMax: Bool = false,
                    isEstimating: Bool = false, estimateFailed: Bool = false,
                    sourceChangedNotice: String? = nil, initialRestoreSyncRunning: Bool = false,
                    ownIdentityID: String? = nil) {
        pairFacts = SendPairFacts(ownIdentityID: ownIdentityID)
        let route = SendPairPolicy.decide(source: source, destination: destination, facts: pairFacts).route
        var preview = SourceFacts(source: source, route: route)
        preview.balance = balanceDuffs.map { .known($0) } ?? .unknown
        preview.fee = isEstimating ? .pending : estimateFailed ? .failed : fee.map { .known($0) } ?? .failed
        preview.funding = .ok
        preview.max = isMax ? .planned(sweepCredits: nil) : nil
        facts = preview
        self.unit = unit
        self.amountText = amountText
        self.amountDuffs = amountDuffs
        self.sourceChangedNotice = sourceChangedNotice
        isInitialRestoreSyncRunning = initialRestoreSyncRunning
    }
    #endif

    // MARK: - Internals

    static let feeFailureHeading = String(localized: "Couldn't calculate the network fee", comment: "External send")
    static let feeFailureText = String(localized: "Check your connection and try again.", comment: "External send")

    // swiftlint:disable line_length
    static let reserveWarningText = String(
        localized: "This leaves less than the DashPay reserve. DashPay actions, like contact requests and profile updates, may stop working.", comment: "External send")
    // swiftlint:enable line_length

    /// A contact's title on the To card and Confirm's To row: its own name, or «Identity Shielded», the account it is
    /// paid on, when it has none, so its username is not shown twice (SCR-04, SCR-07).
    static func contactTitle(of target: ContactTarget) -> String {
        target.ownName ?? title(of: .identityShielded)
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

    /// The label, sanitized. A fetched payment request is named as every confirm screen names it
    /// (`BIP70InteractivePolicy.recipientName`): 🔒 for a verified merchant, "Unverified recipient" for an unsigned
    /// request, named or not. Never an Identity ID's: an identity is named only by Platform (its username) or by the
    /// wallet ("Your identity"), so an unsigned link cannot name someone else's identity as the holder's own.
    static func label(of destination: Destination) -> String? {
        if case .dashPayContact(let target) = destination.type { return contactTitle(of: target) }
        guard destination.type != .identityID else { return nil }
        if let request = destination.verifiedRequest { return request.recipientName }
        guard let label = sanitized(destination.label) else { return nil }
        return destination.isVerifiedMerchant ? "🔒 " + label : label
    }

    /// The message, sanitized; a fetched payment request's note as every confirm screen shows it
    /// (`BIP70InteractivePolicy.note`: an unsigned one's labelled, on one line and capped); an Identity ID's says it
    /// came from the link, apart from the wallet's own notices. A contact has none: Confirm says the contact won't
    /// see who paid (SCR-07).
    static func note(of destination: Destination) -> String? {
        if case .dashPayContact = destination.type { return nil }
        if let request = destination.verifiedRequest { return request.note }
        guard let message = sanitized(destination.message) else { return nil }
        guard destination.type == .identityID else { return message }
        return String(localized: "Message in the link: \(message)", comment: "External send")
    }

    /// The text the sender wrote, with every non-ASCII character spelled out by its Unicode name (a 🔒 reads
    /// `\N{LOCK}`), as the old Send shows a merchant name and memo, so no label can pass for the verified lock.
    private static func sanitized(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed.spellingOutUnicodeNames
    }

    /// "Your identity" or the username of an Identity ID recipient; nil when it has neither.
    static func recipientName(for recipient: IdentityRecipient) -> String? {
        recipient.isOwnCurrentIdentity
            ? String(localized: "Your identity", comment: "External send") : recipient.username
    }

    /// The top-up note Confirm shows when the money goes to the Current identity (AC-12b); nil for someone else's
    /// identity. The Send screen does not repeat it.
    static func recipientNotice(for recipient: IdentityRecipient) -> String? {
        guard recipient.isOwnCurrentIdentity else { return nil }
        return String(localized: "This tops up your own Identity credits.", comment: "External send")
    }

    /// Shielded's or Identity Shielded's balance turning readable, once per turn: Shielded once read and not held,
    /// Identity Shielded once its store has a balance; so a hold's end makes either readable (SCR-04 «source not
    /// read»).
    static func sourceBecameReadable(
        shielded: AnyPublisher<ShieldedBalanceState, Never>, holds: AnyPublisher<ShieldedHoldState, Never>,
        identityShielded: AnyPublisher<IdentityShieldedState, Never>
    ) -> AnyPublisher<SendSource, Never> {
        let shieldedReadable = shielded.combineLatest(holds)
            .map { $1.spendableCredits(of: 0, read: $0.credits) != nil }
            .removeDuplicates()
            .filter { $0 }
            .map { _ in SendSource.shielded }
        let identityShieldedReadable = identityShielded
            .map { state -> Bool in
                if case .available = state { return true }
                return false
            }
            .removeDuplicates()
            .filter { $0 }
            .map { _ in SendSource.identityShielded }
        return shieldedReadable.merge(with: identityShieldedReadable).eraseToAnyPublisher()
    }

    /// The live coordinator's `sourceBecameReadable`, delivered on the main queue.
    static var liveSourceBecameReadable: AnyPublisher<SendSource, Never> {
        let coordinator = PlatformAddressSyncCoordinator.shared
        return sourceBecameReadable(
            shielded: coordinator.$shieldedBalanceState.eraseToAnyPublisher(),
            holds: coordinator.$shieldedHolds.eraseToAnyPublisher(),
            identityShielded: coordinator.identityShielded.$state.eraseToAnyPublisher()
        ).receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    nonisolated static func title(of source: SendSource) -> String {
        switch source {
        case .core: return String(localized: "Core", comment: "External send")
        case .shielded: return String(localized: "Shielded", comment: "External send")
        case .platform: return String(localized: "Platform", comment: "External send")
        case .identity: return String(localized: "Identity", comment: "External send")
        case .identityShielded: return String(localized: "Identity Shielded", comment: "External send")
        }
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

    private var isAffordable: Bool {
        guard let fee, let nativeBalance else { return false }
        guard let native = source == .identity ? amountCredits : amountDuffs else { return false }
        return facts.funding != .refused
            && AmountRules.check(amount: native, source: source, balance: nativeBalance, fee: fee) != .notEnough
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
        let name = Self.title(of: replacement)
        return String(localized: "\(reason.localizedMessage), so the source was changed to \(name).", comment: "External send")
    }

    /// A source operation: cancels the running operations, starts a fresh snapshot for `newSource`, reads its
    /// balance, then runs `work`. A newer source operation cancels it: that one owns the snapshot and what follows,
    /// so `work` ends at the first step that reports it was overtaken, and every later step starts nothing.
    private func readSource(_ newSource: SendSource, max: SourceFacts.Max? = nil, confirmRefusedAmount: Bool = false,
                            then work: @escaping @MainActor () async -> Void) async {
        sourceTask?.cancel()
        amountTask?.cancel()
        facts = SourceFacts(
            source: newSource, route: SendPairPolicy.decide(source: newSource, destination: destination,
                                                            facts: pairFacts).route,
            max: max, confirmRefusedAmount: confirmRefusedAmount)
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
    /// changes nothing once a newer operation cancelled it. Starts nothing when its caller was cancelled. Returns
    /// false when it or its caller was overtaken, so the caller stops there.
    @discardableResult
    private func runAmountOperation(_ work: @escaping @MainActor () async -> Void) async -> Bool {
        guard !Task.isCancelled else { return false }
        amountTask?.cancel()
        if facts.max == .planning { facts.max = nil }
        let task = Task { await work() }
        amountTask = task
        await task.value
        return !task.isCancelled && !Task.isCancelled
    }

    /// Opens the fee-failure dialog on the first `.feeFailed` of a streak; an answered estimate (balance, fee and
    /// funding all read) ends the streak and closes it. An empty source never reaches `.feeFailed`.
    private func syncFeeFailureDialog() {
        if state == .feeFailed {
            guard !isFeeFailureStreakReported else { return }
            isFeeFailureStreakReported = true
            isFeeFailureDialogPresented = true
            DWLogger.log("External send: fee estimate failed, route \(route.map { "\($0)" } ?? "none")")
        } else if facts.knownBalance != nil, facts.knownFee != nil, facts.funding == .ok || facts.funding == .refused {
            isFeeFailureStreakReported = false
            isFeeFailureDialogPresented = false
        }
    }

    /// The text the field shows for `duffs` in the current unit.
    private func shownText(forDuffs duffs: UInt64) -> String {
        switch unit {
        case .dash: return typed(duffs.dashAmount, digits: 8)
        case .fiat: return converter.fiat(forDuffs: duffs).map { typed($0, digits: 2) } ?? ""
        }
    }

    /// Reads the current source's balance again, keeping the amount and its Max intent: a Max, planned or being
    /// re-planned, is planned again on the new balance; a first Max not planned yet (its read found the source held,
    /// or this read overtakes its plan) is planned as a first Max.
    private func rereadSource() async {
        let max: SourceFacts.Max? = switch facts.max {
        case .planned, .replanning, .unplanned: .replanning
        case .planning: .planning
        case nil: nil
        }
        await readSource(source, max: max, confirmRefusedAmount: facts.confirmRefusedAmount) {
            if let max, self.facts.max == max { guard await self.replanMax() else { return } }
            await self.runEstimate()
        }
    }

    /// Re-plans Max after a balance read only while the amount is still the Max being re-planned: an amount typed
    /// during the read cleared it and is newer. Returns false when it was overtaken.
    private func replanMaxIfStillMax() async -> Bool {
        guard facts.max == .replanning else { return true }
        return await replanMax()
    }

    /// Plans Max on a fresh source snapshot, whose fee is pending: the Identity Max is planned from the fee, so it is
    /// estimated first; the route planners read their own. Every plan after a balance read (a Max tap, a source pick,
    /// a refusal from Confirm) goes through here. Returns false when it was overtaken.
    private func replanMax() async -> Bool {
        if source == .identity { guard await runEstimate() else { return false } }
        return await planMax()
    }

    /// Fills the Max amount: the route's planner, or the Identity rule. When a first plan finds nothing the typed
    /// amount stays and the balance check applies to it; when a re-plan finds nothing the amount on screen is an
    /// earlier Max, which stays `.unplanned` (Try again plans it again) and is never sent as a typed amount. For a
    /// contact, first plan or re-plan, the amount is cleared and the Max stays `.unplanned`, so Send says why. A
    /// plan that a source change or an amount edit overtook while it ran is dropped: its amount is not for the route
    /// or the amount now on screen. Returns false when it was overtaken.
    @discardableResult
    private func planMax() async -> Bool {
        guard let route else { return true }
        // Nothing is planned from a source held after a transfer: the Max stays as it is (`.planning` for a first
        // Max), and the read when the hold ends (`rereadSource`) plans it.
        guard facts.balance != .held else { return true }
        return await runAmountOperation {
            if self.facts.max != .replanning { self.facts.max = .planning }
            let plan: SendMaxPlan?
            if self.source == .identity {
                plan = await self.identityMaxDuffs().map { SendMaxPlan(duffs: $0, sweepCredits: nil) }
            } else {
                plan = await self.maxPlanner.maxPlan(route: route)
            }
            guard !Task.isCancelled else { return }
            guard let plan else {
                // A plan that found nothing may be a hold that started while it ran: the Max stays as it is, and
                // the read when the hold ends plans it.
                guard !(await self.isSourceHeldNow(ifRefused: true, after: "Max plan")), !Task.isCancelled else {
                    return
                }
                if self.isContact {
                    DWLogger.log("Contact payment Send: Max not planned")
                    // A contact's Max that finds no plan, first or again, stays a Max that is not sent, so Send says
                    // why; no number is left on screen that no plan backs (AC-06).
                    self.amountDuffs = 0
                    self.amountText = ""
                    self.facts.max = .unplanned
                    return
                }
                self.facts.max = self.facts.max == .replanning ? .unplanned : nil
                return
            }
            self.amountDuffs = plan.duffs
            self.amountText = plan.duffs > 0 ? self.shownText(forDuffs: plan.duffs) : ""
            self.facts.max = plan.duffs > 0 ? .planned(sweepCredits: plan.sweepCredits) : nil
            // A planned Max is a new amount: a refusal Continue could help was about the old one, whichever path
            // planned it (Try again, a re-read, a return to Send).
            if self.isContact { self.clearContinuableContactRefusal() }
        }
    }

    private func identityMaxDuffs() async -> UInt64? {
        guard let nativeBalance, let fee else { return nil }
        switch AmountRules.identityMax(balanceCredits: nativeBalance, feeCredits: fee) {
        case .amount(let credits): return AmountRules.dashValue(of: credits)
        case .disabledReserveSpent: return 0
        }
    }

    /// Estimates the fee for the route and amount and asks whether the route's funding step can pay the amount; an
    /// unknown answer fails like the fee, with Try again. An answer that a later operation has overtaken is dropped.
    /// With `reusingKnownFee`, a route whose fee ignores the amount keeps the fee it already has, without Continue
    /// turning into progress; a failed or running estimate is never reused. The funding check runs either way.
    @discardableResult
    private func runEstimate(reusingKnownFee: Bool = false) async -> Bool {
        guard let route else { return true }
        // A held source is not read: no fee, funding or feature 1 check runs from it until the hold ends.
        guard facts.balance != .held else { return true }
        return await runAmountOperation {
            let amount = self.amountDuffs
            let isMax = self.isMax
            let reused = reusingKnownFee && route.hasAmountIndependentFee ? self.facts.knownFee : nil
            if reused == nil { self.facts.fee = .pending }
            self.facts.funding = .pending
            // An earlier amount's or source's answer from feature 1 is not this one's (AC-08).
            self.contactPlanRefusal = nil
            let result: SendFeeEstimate
            if let reused {
                result = .fee(reused)
            } else {
                result = await self.feeEstimator.estimate(route: route, amount: amount)
            }
            let estimatedFee: UInt64? = switch result {
            case .fee(let value, _): value
            case .unavailable: nil
            }
            let fundable = await self.maxPlanner.canFund(
                route: route, amount: amount, fee: estimatedFee, isMax: isMax)
            guard !Task.isCancelled else { return }
            // A failed estimate or a refused funding may be a hold that started while they ran: nothing of them is
            // shown for a source held now.
            let refused = estimatedFee == nil || SourceFacts.Funding(fundable) != .ok
            guard !(await self.isSourceHeldNow(ifRefused: refused, after: "estimate")), !Task.isCancelled else {
                return
            }
            self.facts.fee = estimatedFee.map { .known($0) } ?? .failed
            // The funding stays pending, and Continue off, until feature 1 answered for this amount.
            await self.checkContactSource(route: route, amount: amount, isMax: isMax || self.facts.max == .unplanned)
            guard !Task.isCancelled else { return }
            // Any Max with no plan is a refusal, whatever a contact's feature 1 check answered (nothing found, or no
            // plan made) and on a route with no such check.
            let refusedAfterCheck = self.contactPlanRefusal != nil || self.contactMaxRefusal != nil
                || self.facts.max == .unplanned
            guard !(await self.isSourceHeldNow(ifRefused: refusedAfterCheck, after: "feature 1's check")),
                  !Task.isCancelled else { return }
            self.facts.funding = SourceFacts.Funding(fundable)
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

private extension SendPairDecision {
    var route: SendRoute? {
        if case .route(let route) = self { return route }
        return nil
    }
}
