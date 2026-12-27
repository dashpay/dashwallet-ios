//
//  SendViewModel.swift
//  DashWallet
//

import Combine
import Foundation
import SwiftDashSDK
import UIKit

@MainActor
final class SendViewModel: ObservableObject {

    /// What the entered address IS — decoded from the text, never guessed.
    /// Shielded carries the recipient's raw 43-byte Orchard payload so the
    /// confirm flow doesn't have to re-decode the bech32m.
    enum DestinationKind: Equatable {
        case core
        case platform
        case shielded(raw43: Data)

        var network: ChainNetwork {
            switch self {
            case .core: return .core
            case .platform: return .platform
            case .shielded: return .shielded
            }
        }
    }

    /// Every (source balance → destination address type) leg the Send screen
    /// can execute. Core → Core rides the classic L1 payment processor; the
    /// rest run through `ShieldedTransferCoordinator` / the Platform seam.
    enum Route: Equatable {
        case coreToCore
        /// BIP44 UTXOs → asset lock → Type 18 shield note for the
        /// recipient's Orchard address. The pool fee rides on top: the
        /// coordinator locks `amount + pool_fee`, so the recipient receives
        /// the full typed amount.
        case coreToShielded
        case platformToPlatform
        case platformToCore
        /// Platform Payment credits → Type 15 shield note assigned to the
        /// recipient's Orchard address (`shieldedShieldToRecipient`). Same
        /// input selection and flat fee as the internal shield; the note
        /// funds the RECIPIENT's pool.
        case platformToShielded
        case shieldedToCore
        case shieldedToPlatform
        case shieldedToShielded
    }

    @Published var addressText: String = "" {
        didSet { destinationDidChange() }
    }
    @Published private(set) var destination: DestinationKind? = nil
    /// The wallet and DashPay identity the contact was chosen from,
    /// captured with it. A Platform- or Shielded-funded payment is checked
    /// against it before and after every await; nil when either was not
    /// ready, which leaves only the Transparent balance on offer and Send
    /// refusing. Plain data, so declared in every target; only
    /// `setContactRecipient` sets either.
    private(set) var contactPaymentRecipient: ContactPaymentRecipient?
    /// True when more than one balance could fund this contact payment at
    /// the time the contact was chosen, so the flow asks which one (the
    /// From step) instead of going straight to the amount.
    private(set) var contactOffersSourceChoice = false
    /// The balances this contact payment may be paid from, fixed with the
    /// source when the contact is chosen (`contactSourcePlan`).
    private var contactSources: [ChainNetwork] = [.core]
    /// The host offers only the Transparent balance (the contact profile's Pay).
    private(set) var contactIsTransparentOnly = false
    /// A confirmed send is waiting for the network (`SendInFlight`): from the broadcast to its
    /// outcome. The amount step's Continue shows progress and the step cannot be left meanwhile,
    /// so the outcome lands on the screen the send ran from.
    @Published private(set) var isSendWaitingForNetwork = SendInFlight.isActive

    #if DASHPAY
    /// The DashPay contact this send pays, when the flow was opened from the
    /// contact picker instead of the address field.
    ///
    /// Mutually exclusive with `addressText`: a contact payment has no address
    /// to type, so `trimmedAddress` stays empty for this send's whole life and
    /// the recipient is rendered from the contact instead.
    @Published private(set) var contactRecipient: ContactItem?
    /// The contact review's lifecycle; see `ContactPaymentReview`.
    @Published private var contactReview = ContactPaymentReview()
    /// True from the review's Send (`confirmContactReview`) until
    /// `sendToContact` has finished — including the moment the review is
    /// still closing and the spend has not started. The amount step's Send
    /// shows progress, `canContinue` refuses a second tap, and the hosts hold
    /// their back and dismiss gestures.
    var isSendingToContact: Bool { contactReview.isSending }
    /// While the payment is being signed, and from the review's Send to the
    /// end of the broadcast. Leaving the step then would strand a signed
    /// payment or hide its outcome. False while the review itself is open —
    /// the review sheet covers the step then.
    var isContactPaymentInFlight: Bool { isPreparingContactPayment || contactReview.isSending }
    /// The step is busy with a send: a contact payment in flight or any send waiting for the
    /// network. The host holds its back and dismiss gestures while it is true.
    var isSendBusyPublisher: AnyPublisher<Bool, Never> {
        $isSendWaitingForNetwork
            .combineLatest($contactReview.map(\.isSending), $isPreparingContactPayment)
            .map { $0 || $1 || $2 }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
    /// The duffs on the contact review; see `ContactPaymentReview.duffs`.
    var contactReviewDuffs: UInt64? { contactReview.duffs }
    /// The exact network fee of the payment on the review.
    var contactReviewFeeDuffs: UInt64? { contactReview.feeDuffs }
    /// Amount plus fee, as the SDK computed it for the signed payment.
    var contactReviewTotalDuffs: UInt64? { contactReview.totalDuffs }
    /// From the Send tap on the amount step until the review opens: the
    /// signing.
    @Published private(set) var isPreparingContactPayment = false
    /// The signed payment the open review shows; broadcast by
    /// `sendToContact`, abandoned when the review closes without Send.
    private var preparedContactPayment: WalletSendService.PreparedContactPayment?
    /// The abandon of the last closed review. The next prepare waits for it,
    /// or that payment's inputs would still be reserved when it selects.
    private var pendingContactAbandon: Task<Void, Never>?
    /// Changes every time a review opens on a new signed payment, so a
    /// review's late close can be told from the next review's.
    private(set) var contactReviewID = 0

    /// SDK failure from the last contact send, surfaced by
    /// `amountValidationMessage`. A cancelled PIN prompt never lands here, and
    /// a balance miss is `contactBalanceMissDuffs`.
    @Published private(set) var contactSendError: String?
    /// Keeps `contactRecipient` current; see `setContactRecipient`.
    private var contactRefresh: AnyCancellable?
    /// Keeps the payment lock current while the step is open.
    private var contactLockRefresh: AnyCancellable?
    /// Where the step reads a contact's current state.
    private var contactLookup: @MainActor (Data) -> ContactItem? = {
        SwiftDashSDKContactsService.shared.contactItem(for: $0)
    }

    /// A contact send step that reads contacts from `contactLookup` instead
    /// of the contacts service.
    convenience init(
        contactLookup: @escaping @MainActor (Data) -> ContactItem?,
        contactPayableDuffs: (@MainActor (ChainNetwork) -> UInt64)? = nil
    ) {
        self.init()
        self.contactLookup = contactLookup
        self.contactPayableDuffsOverride = contactPayableDuffs
    }

    /// Replaces `contactPayableDuffs(from:)` for a test.
    private var contactPayableDuffsOverride: (@MainActor (ChainNetwork) -> UInt64)?

    /// The contact is not among the active wallet's established contacts any
    /// more — removed, or the active wallet has no such contact. Cleared when
    /// an established snapshot of it comes back: a sync can briefly publish an
    /// empty list.
    @Published private(set) var isContactRecipientGone = false
    /// The reviewed duffs the last contact send found to be more than the
    /// wallet could send. Kept until the amount changes; its message is built
    /// when read (`contactBalanceMissMessage`), so it shows only while the
    /// spendable figure still falls short.
    @Published private var contactBalanceMissDuffs: UInt64?
    /// Why the reviewed amount of a missed send still cannot go — "still
    /// confirming" when waiting covers it, otherwise "Insufficient balance" —
    /// or nil once it fits. Recomputed on every render, against the figures as
    /// they read then; the screen re-renders when they move (see `init`).
    private var contactBalanceMissMessage: String? {
        contactBalanceMissDuffs.flatMap { coreToCoreShortfallMessage(requestedDuffs: $0) }
    }

    /// The amount a contact review shows, from the moment it opens until the
    /// spend takes it. Separate from the view model so the rules that decide
    /// which duffs are spent, and how often, are testable on their own.
    struct ContactPaymentReview: Equatable {
        /// Fixed when the review opened and spent as it is. A fiat entry
        /// converts at the live rate, so reading the entry again at the Send
        /// tap would pay a figure the user never saw.
        private(set) var duffs: UInt64?
        /// The exact fee of the signed payment behind the review.
        private(set) var feeDuffs: UInt64?
        /// Amount plus fee of that payment.
        private(set) var totalDuffs: UInt64?
        /// From the review's Send until the spend has finished.
        private(set) var isSending = false

        /// Opens the review on a payment of `duffs` that pays `feeDuffs` and
        /// takes `totalDuffs` in all.
        /// - Returns: false while a send is in flight, and nothing changes.
        mutating func begin(duffs: UInt64, feeDuffs: UInt64, totalDuffs: UInt64) -> Bool {
            guard !isSending else { return false }
            self.duffs = duffs
            self.feeDuffs = feeDuffs
            self.totalDuffs = totalDuffs
            return true
        }

        /// The review's Send: commits the reviewed amount.
        mutating func confirm() {
            guard duffs != nil, !isSending else { return }
            isSending = true
        }

        /// The review closed without Send. A committed amount stays.
        mutating func cancel() {
            guard !isSending else { return }
            duffs = nil
            feeDuffs = nil
            totalDuffs = nil
        }

        /// The committed amount, handed out once: a second call gets nil.
        mutating func take() -> UInt64? {
            guard isSending, let duffs else { return nil }
            self.duffs = nil
            feeDuffs = nil
            totalDuffs = nil
            return duffs
        }

        /// The spend that `take` started has finished, either way.
        mutating func finish() {
            isSending = false
        }
    }
    #else
    var isSendBusyPublisher: AnyPublisher<Bool, Never> {
        $isSendWaitingForNetwork.removeDuplicates().eraseToAnyPublisher()
    }
    #endif
    /// The balance the user is sending FROM. Constrained to
    /// `validSources`; re-picked automatically when the destination changes.
    @Published var source: ChainNetwork = .core {
        didSet { sourceDidChange() }
    }
    /// True once the From step has been changed by the user. Until then the
    /// source is derived from the destination on every address change: the
    /// initial `.core` is a placeholder, not a decision, and treating it as
    /// one is what left a pasted shielded address funded from the
    /// transparent balance.
    private var userPickedSource = false
    /// Set while `destinationDidChange` derives the source, so its write to
    /// `source` isn't mistaken for a user pick.
    private var isDerivingSource = false
    private var isApplyingMax = false
    /// Set while a unit switch re-renders the amount.
    private var isConvertingUnit = false
    @Published var amountText: String = "0" {
        didSet {
            // Only the user's edit ends a hand-off (their Max tap ends it in
            // `fillMaxFromWallet`): Max re-applied after a quote or a
            // balance publication, or the amount re-rendered in the other
            // unit, is not a new entry.
            if !isApplyingMax, !isConvertingUnit, amountText != oldValue { endSendHandOff() }
            #if DASHPAY
            // A new amount is a new attempt — including one Max filled in, so
            // this precedes the guard below. The previous failure described an
            // amount that is no longer on screen, and it is read ahead of
            // every affordability check in `amountValidationMessage`.
            contactSendError = nil
            if contactBalanceMissDuffs != nil { contactBalanceMissDuffs = nil }
            #endif
            guard !isApplyingMax else { return }
            invoiceAmountDuffs = nil
            clearShieldedMaxSelection()
        }
    }
    @Published private(set) var isFullShieldedSweep = false
    @Published private(set) var shieldedMaxNotice: String?

    /// Core → Shielded Max to an external Orchard address: the same SDK
    /// wallet drain as the internal transfer's Max, with the recipient taken
    /// from the destination at confirm. Status, estimate and recovery are the
    /// shared controller's; this model applies its estimate to the amount.
    private(set) lazy var coreDrainMax = CoreShieldedDrainMaxController(dependencies: .init(
        insufficientFundsMessage: { [weak self] in
            guard let self else { return "" }
            return InternalTransferViewModel.coreDrainInsufficientFundsMessage(
                coreSpendableDuffs: self.coreSpendableDuffs, coreBalanceDuffs: self.coreBalanceDuffs)
        },
        applyEstimate: { [weak self] duffs in self?.applyCoreDrainEstimate(duffs) },
        onContextChanged: { [weak self] in
            guard let self else { return }
            self.clearShieldedMaxSelection()
            self.amountText = "0"
        },
        completionMessage: { _ in
            String(localized: "The pending Max transfer completed.", comment: "Send: Core drain recovery success")
        }))
    private var coreDrainMaxCancellable: AnyCancellable?

    var isCoreShieldedDrain: Bool { coreDrainMax.isActive }
    var isCoreDrainLoading: Bool { coreDrainMax.isLoading }
    var coreShieldedDrainConfirmation: CoreShieldedDrainConfirmation? { coreDrainMax.confirmation }
    var coreDrainEstimateNotice: String? { coreDrainMax.estimateNotice }
    var coreDrainCompletionNotice: String? { coreDrainMax.completionNotice }
    var coreDrainActionTitle: String? { coreDrainMax.actionTitle }

    var coreDrainDashDisplay: String? {
        guard isCoreShieldedDrain else { return nil }
        return CoreShieldedDrainDisplay.dashAmount(
            estimatedRecipientCredits: coreShieldedDrainConfirmation?.estimatedRecipientCredits)
    }

    var coreDrainFiatDisplay: String? {
        guard isCoreShieldedDrain else { return nil }
        return CoreShieldedDrainDisplay.fiatAmount(
            estimatedRecipientCredits: coreShieldedDrainConfirmation?.estimatedRecipientCredits,
            dashAmount: parsedDashAmount, currency: fiatCurrencyCode)
    }

    @discardableResult
    func performCoreDrainAction() -> Task<Void, Never>? {
        coreDrainMax.performAction()
    }

    /// What Continue hands the confirm sheet for a Max drain, FROZEN at that
    /// tap: the sheet must not re-read a live estimate that a balance refresh
    /// can withdraw while it is up, or the drain would silently turn back into
    /// a typed-amount send. The SDK settles the exact amount at confirm.
    struct CoreDrainSubmission: Equatable {
        let confirmation: CoreShieldedDrainConfirmation
        let dashDuffs: Int64
        let fiatText: String
    }

    /// Frozen by `freezeCoreDrainSubmission()` at Continue and read by the
    /// confirm sheet. Held here rather than in view state: a sheet's content
    /// closure can carry the body that preceded the tap, where fresh view
    /// state is still nil, while this object is always read live.
    private(set) var frozenCoreDrainSubmission: CoreDrainSubmission?

    func freezeCoreDrainSubmission() {
        guard isCoreShieldedDrain, let confirmation = coreShieldedDrainConfirmation else {
            frozenCoreDrainSubmission = nil
            return
        }
        frozenCoreDrainSubmission = CoreDrainSubmission(
            confirmation: confirmation, dashDuffs: dashDuffs, fiatText: fiatAmountString)
    }
    /// What the Platform → Core confirm sheet shows and submits: the amount
    /// the SDK accepted and the fee it reported for it, taken together at
    /// Continue. The sheet must not read them live — a rate change under a
    /// typed fiat amount would put an unchecked amount on it.
    struct PlatformWithdrawalSubmission {
        let dashDuffs: Int64
        let creditsAmount: UInt64
        let fiatText: String
        let feeCredits: UInt64
    }

    private(set) var frozenPlatformWithdrawal: PlatformWithdrawalSubmission?

    /// Freezes the Platform → Core submission. `false` when that route is
    /// active and the SDK has not accepted exactly the amount on screen now;
    /// the sheet must not open then.
    func freezePlatformWithdrawal() -> Bool {
        guard route == .platformToCore else {
            frozenPlatformWithdrawal = nil
            return true
        }
        let credits = creditsPreview
        guard let fee = PlatformWithdrawalAmountPolicy.feeCredits(
            requestedCredits: credits, state: withdrawalAmountState)
        else {
            frozenPlatformWithdrawal = nil
            // The screen showed an open Continue for an earlier amount:
            // redraw it, which also sends the current amount to the checker.
            objectWillChange.send()
            return false
        }
        frozenPlatformWithdrawal = PlatformWithdrawalSubmission(
            dashDuffs: dashDuffs, creditsAmount: credits, fiatText: fiatAmountString,
            feeCredits: fee)
        return true
    }

    /// The Core → Shielded lock's miner fee, quoted once at Continue
    /// (`freezeCoreLockMinerFee()`). The confirm sheet shows it and passes it
    /// to the SDK as the lock's fee ceiling, so the fee shown is the most the
    /// lock can pay. Nil on every other route and on Max.
    private(set) var frozenCoreLockMinerFeeDuffs: UInt64?

    /// Freezes the Core → Shielded lock's miner fee. `false` when that route
    /// is active and no fee can be quoted for the amount on screen now; the
    /// sheet must not open then.
    func freezeCoreLockMinerFee() -> Bool {
        guard route == .coreToShielded, !isCoreShieldedDrain else {
            frozenCoreLockMinerFeeDuffs = nil
            return true
        }
        guard let feeDuffs = coreToShieldedLockMinerFeeDuffs else {
            frozenCoreLockMinerFeeDuffs = nil
            // The screen showed an open Continue for an earlier coin set:
            // redraw it.
            objectWillChange.send()
            return false
        }
        frozenCoreLockMinerFeeDuffs = feeDuffs
        return true
    }

    /// Core → Shielded: the lock value for the amount on screen, the amount
    /// plus the pool fee. Nil when the pool fee is unavailable or the sum
    /// overflows.
    private var coreToShieldedLockDuffs: UInt64? {
        guard let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits else { return nil }
        return CoreToShieldedAmountPolicy.lockValueDuffs(
            forAmountDuffs: dashDuffsUnsigned, poolFeeCredits: poolFeeCredits)
    }

    /// The miner fee `AssetLockFeeQuote` gives for that lock now; nil when the
    /// coins cannot be read or cannot cover it.
    private var coreToShieldedLockMinerFeeDuffs: UInt64? {
        coreToShieldedLockDuffs.flatMap { AssetLockFeeQuote.feeDuffs(lockDuffs: $0) }
    }

    /// The largest Core → Shielded amount: the spendable balance and the
    /// largest lock the final pooled coins fund, less the pool fee. An amount
    /// above it has no lock miner fee quote (`AssetLockFeeQuote`).
    static func coreToShieldedCeilingDuffs(spendableDuffs: UInt64, finalCoinValues: [UInt64],
                                           poolFeeDuffs: UInt64) -> UInt64 {
        let lockMaxDuffs = AssetLockInputPolicy.maxLockDuffs(utxoValues: finalCoinValues)
        return SwiftDashSDKWalletState.feeAwareMax(spendable: min(spendableDuffs, lockMaxDuffs), reserve: poolFeeDuffs)
    }

    /// Exact duff amount selected by Max. The two-decimal fiat value is only
    /// its display representation and must not be converted back for sending.
    private var maxAmountDuffs: UInt64?
    /// A scanned invoice's amount, exact in duffs until the user edits it:
    /// switching to fiat changes only how it is shown.
    private var invoiceAmountDuffs: UInt64?
    private var shieldedSweepAmountCredits: UInt64?
    @Published var unit: InternalTransferUnit = .dash {
        didSet {
            guard oldValue != unit else { return }
            if let maxAmountDuffs {
                isApplyingMax = true
                defer { isApplyingMax = false }
                applyMaxAmountText(maxAmountDuffs)
            } else if let invoiceAmountDuffs {
                // Drawn from the stored duffs, never from the other unit's
                // rounded text. Without a rate the amount stays in its unit.
                guard let text = Self.exactAmountText(invoiceAmountDuffs, in: unit) else {
                    unit = oldValue
                    return
                }
                isApplyingMax = true
                defer { isApplyingMax = false }
                amountText = text
            } else {
                // The same amount in the other unit: not a new entry.
                isConvertingUnit = true
                defer { isConvertingUnit = false }
                convertAmountText(from: oldValue, to: unit)
            }
        }
    }
    @Published private(set) var clipboardSuggestion: ClipboardSuggestion? = nil
    /// One token per address form that currently wants automatic reads. A set
    /// rather than a flag because a host with animated tabs keeps the outgoing
    /// form alive after the incoming one appeared: both are registered at
    /// once, and the outgoing one's removal drops only its own registration.
    private var clipboardMonitors: Set<UUID> = []
    /// The "Send to Address" shortcut's intent, held until a read this screen
    /// was actually allowed to make has run — a deferred or denied read must
    /// not silently consume it.
    private var appliesClipboardSuggestionWhenAvailable = false
    /// Granted by the host for as long as its send surface is on screen.
    /// Closed by default: a host that never opts in must not have the user's
    /// pasteboard read behind its back.
    var isClipboardReadAllowed: () -> Bool = { false }

    // Balances — same feeds as `InternalTransferViewModel` (BIP44 duffs,
    // DIP-17 credits, Orchard credits).
    @Published private(set) var coreBalanceDuffs: UInt64 = 0

    /// L1-fee-aware spendable Core balance — the same envelope Max fills.
    /// Core → Shielded validation checks the fee-inclusive lock against this,
    /// mirroring the internal transfer's `coreSpendableDuffs`.
    var coreSpendableDuffs: UInt64 {
        SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
    }
    /// The routes whose render reads the pooled figure — the fee-aware
    /// ceiling and reserve, and `sendVerdict`: a contact payment and
    /// Core → Shielded. A plain Core send is held to `coreBalanceDuffs`.
    private var readsCoreSpendable: Bool {
        #if DASHPAY
        if contactRecipient != nil { return true }
        #endif
        return route == .coreToShielded
    }
    @Published private(set) var platformCredits: UInt64 = 0
    @Published private(set) var platformBalanceState: PlatformBalanceState = .unavailable
    @Published private(set) var shieldedBalanceState: ShieldedBalanceState = .unavailable
    var shieldedBalance: UInt64 { shieldedBalanceState.credits ?? 0 }

    /// Largest amount the pool can fund inside ONE transition: the note-aware
    /// payout Max produces, never above the maximum withdrawal on a withdrawal
    /// (`spendCeilingCredits`). Above the notes the bundle would exceed the
    /// 20 KiB state-transition limit, above the maximum Platform refuses it.
    /// 0 when no note pays its fee (`.insufficientForFee`); `nil` while the
    /// notes cannot establish one (an earlier spend confirming, reconciling,
    /// unread or an unpriced fee): the amount screen then falls back to the
    /// balance envelope, within the withdrawal range (`withdrawalRangeError`).
    @Published private(set) var shieldedSpendCeilingCredits: UInt64?

    /// The SDK's range for a Platform → Core withdrawal, asked with one
    /// credit (`PlatformWithdrawalAmountPolicy.maxProbeCredits`) for the
    /// maximum it carries — same semantics as the internal transfer's: Max
    /// fills from it.
    @Published private(set) var withdrawalMaxProbe: PlatformWithdrawalMaxProbe = .idle
    private var preflightTask: Task<Void, Never>?
    /// The cached balance when the probe was asked; a changed balance asks again.
    private var withdrawalMaxProbeBalance: UInt64?

    /// The SDK's answer about withdrawing the amount on screen (Platform →
    /// Core) — same semantics as the internal transfer's: anything but a
    /// positive answer for exactly this amount keeps Continue closed.
    @Published private(set) var withdrawalAmountState: PlatformWithdrawalAmountCheckState = .idle
    private lazy var withdrawalAmountChecker = PlatformWithdrawalAmountChecker(
        preflight: { amountCredits in
            try await PlatformWithdrawalAmountCheck.preflight(recipientCredits: amountCredits)
        },
        onChange: { [weak self] state in
            guard let self, self.withdrawalAmountState != state else { return }
            self.withdrawalAmountState = state
            if PlatformWithdrawalAmountPolicy.amountAnswerClearsMaxNotice(state: state) {
                self.updateWithdrawalMaxNotice(to: nil)
            }
        })
    /// The line Max put under the amount when it had no Platform → Core
    /// maximum to fill. Kept so the answers that arrive later can take it
    /// down or replace it, and only while it is still the line on screen.
    private var withdrawalMaxNotice: String?

    /// Live result of `preflightShield()` for the Platform → Shielded route —
    /// the SDK's account/address-aware capacity (the aggregate Platform
    /// balance is NOT the authority). `nil` while unknown; affordability
    /// fails closed.
    @Published private(set) var platformShieldCapacity: PlatformShieldCapacity?
    /// True when the last shield preflight ATTEMPT failed (threw), as
    /// opposed to still resolving — distinguishes "checking…" (quiet)
    /// from "could not check" (explained inline).
    @Published private(set) var shieldPreflightFailed = false
    private var shieldPreflightTask: Task<Void, Never>?

    /// Drives the one-time restore gate reactively. A normal catch-up may set
    /// this to false, but it only blocks while the recovery marker is active.
    ///
    /// Seeded from the monitor in `init()` rather than here: a property default
    /// runs in EVERY initializer, and the preview initializer must not spin up
    /// the sync monitor singleton.
    @Published private(set) var isChainSynced = false

    private var cancellables = Set<AnyCancellable>()

    #if DEBUG
    /// True only for `makeForPreview` instances — see the guard in `deinit`.
    private var isPreviewInstance = false
    #endif

    /// Set by the balance-row send sheet: the source is fixed to the tapped
    /// balance instead of being user-pickable, and an address whose type
    /// that balance can't pay surfaces as a mismatch (`pinnedSourceMismatch`)
    /// rather than silently re-picking the source.
    let pinnedSource: ChainNetwork?

    deinit {
        #if DEBUG
        // Preview instances never registered — building the monitor here just
        // to unregister would start reachability inside the canvas.
        if isPreviewInstance { return }
        #endif
        // The monitor holds observers strongly — without this the VM (and
        // its Combine pipelines) outlive the screen.
        SyncingActivityMonitor.shared.remove(observer: self)
    }

    init(pinnedSource: ChainNetwork? = nil) {
        self.pinnedSource = pinnedSource
        if let pinnedSource {
            source = pinnedSource
        }
        SyncingActivityMonitor.shared.add(observer: self)
        isChainSynced = SyncingActivityMonitor.shared.state == .syncDone

        // Both notifications are posted on the main queue, in claim order.
        NotificationCenter.default.publisher(for: SendInFlight.didBeginNotification).map { _ in true }
            .merge(with: NotificationCenter.default.publisher(for: SendInFlight.didEndNotification).map { _ in false })
            .sink { [weak self] in self?.isSendWaitingForNetwork = $0 }
            .store(in: &cancellables)

        // A nested `ObservableObject` does not announce through its owner.
        coreDrainMaxCancellable = coreDrainMax.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        // `objectWillChange` fires before the change; the hop to the run loop
        // reads the state after it.
        objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncWithdrawalAmountCheck() }
            .store(in: &cancellables)

        // A typed fiat amount is another DASH amount after a rate change, and
        // nothing publishes that: announce it, so the screen and the amount
        // check both follow.
        CurrencyExchanger.shared
            .observeRateChanges { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Another wallet can hold the same total: an answer about the
        // previous one must not stand.
        NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // Another wallet or network: the handed-off send spent the
                // previous one's balance. A rebind of the same wallet keeps it.
                if self.activeWalletContext() != self.handOffWalletContext { self.endSendHandOff() }
                self.withdrawalAmountChecker.reset()
                self.preflightTask?.cancel()
                self.preflightTask = nil
                self.withdrawalMaxProbe = .idle
                self.refreshWithdrawalPreflight()
                self.syncWithdrawalAmountCheck()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isCoreShieldedDrain else { return }
                self.clearShieldedMaxSelection()
                self.amountText = "0"
                self.shieldedMaxNotice = CoreShieldedDrainService.ServiceError.contextChanged.localizedDescription
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshClipboardSuggestion() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshClipboardSuggestion() }
            .store(in: &cancellables)

        coreBalanceDuffs = SwiftDashSDKWalletState.shared.balance?.total ?? 0
        platformBalanceState = PlatformAddressSyncCoordinator.shared.platformBalanceState
        platformCredits = platformBalanceState.credits ?? 0

        SwiftDashSDKWalletState.shared.$balance
            .receive(on: RunLoop.main)
            .sink { [weak self] balance in
                self?.coreBalanceDuffs = balance?.total ?? 0
            }
            .store(in: &cancellables)

        // The contact and Core → Shielded routes judge their amount on the
        // pooled figure, which lands after the balance event, and on coins
        // that confirm without moving the total — so their verdict ("still
        // confirming" or "Insufficient balance") can change with nothing here
        // changing. Redraw them on every verdict input.
        SwiftDashSDKWalletState.shared.sendVerdictInputsPublisher
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.readsCoreSpendable else { return }
                self.objectWillChange.send()
            }
            .store(in: &cancellables)

        // A drain refresh drops the estimate (disabling Continue) and, with a
        // pending marker, queries the SDK, so only a changed balance earns one.
        SwiftDashSDKWalletState.shared.$balance
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.coreDrainMax.refresh() }
            .store(in: &cancellables)

        PlatformAddressSyncCoordinator.shared.$platformBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.platformBalanceState = state
                let credits = state.credits ?? 0
                // Only a CHANGED balance restarts the shield preflight —
                // the publisher re-emits on every sync pass, and a restart
                // clears the capacity (fails closed), which would flicker
                // and could starve the preflight of time to resolve.
                let changed = self.platformCredits != credits
                self.platformCredits = credits
                if changed { self.restartShieldPreflightOnBalanceChange() }
            }
            .store(in: &cancellables)

        shieldedBalanceState = PlatformAddressSyncCoordinator.shared.shieldedBalanceState
        PlatformAddressSyncCoordinator.shared.$shieldedBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.shieldedBalanceState = state
                self?.refreshShieldedSpendCeiling()
            }
            .store(in: &cancellables)
    }

    #if DEBUG
    /// Lightweight initializer used only by SwiftUI previews. Sets the balances
    /// and the typed destination directly and skips the sync-monitor,
    /// pasteboard and wallet-state wiring the real `init()` sets up.
    ///
    /// Property observers do not fire during initialization, so assigning
    /// `addressText` here also skips the destination parse and preflight the
    /// real screen would run on every keystroke.
    private init(
        previewPinnedSource: ChainNetwork?,
        previewSource: ChainNetwork,
        previewAddressText: String,
        previewAmountText: String,
        previewCoreDuffs: UInt64,
        previewPlatformCredits: UInt64,
        previewShieldedCredits: UInt64,
        previewIsChainSynced: Bool
    ) {
        pinnedSource = previewPinnedSource
        isPreviewInstance = true
        source = previewSource
        addressText = previewAddressText
        amountText = previewAmountText
        coreBalanceDuffs = previewCoreDuffs
        platformCredits = previewPlatformCredits
        shieldedBalanceState = .refreshed(previewShieldedCredits)
        isChainSynced = previewIsChainSynced
    }

    /// Preview view model with stubbed balances. Core is in duffs (1e8 per
    /// DASH), Platform and Shielded in credits (1e11 per DASH); the defaults
    /// are 2.45 / 1.2 / 0.785 DASH.
    ///
    /// `destination` stays `nil` because the address parse never runs here, so
    /// the screen renders its address-entry step rather than a resolved
    /// recipient.
    static func makeForPreview(
        pinnedSource: ChainNetwork? = nil,
        source: ChainNetwork = .core,
        addressText: String = "",
        amountText: String = "0",
        coreDuffs: UInt64 = 245_000_000,
        platformCredits: UInt64 = 120_000_000_000,
        shieldedCredits: UInt64 = 78_500_000_000,
        isChainSynced: Bool = true
    ) -> SendViewModel {
        SendViewModel(
            previewPinnedSource: pinnedSource,
            previewSource: source,
            previewAddressText: addressText,
            previewAmountText: amountText,
            previewCoreDuffs: coreDuffs,
            previewPlatformCredits: platformCredits,
            previewShieldedCredits: shieldedCredits,
            previewIsChainSynced: isChainSynced)
    }
    #endif

    /// Fee kind for the pool-spending routes; `nil` for every other route.
    private func shieldedFeeKind(for route: Route?) -> PlatformWalletManager.ShieldedFeeKind? {
        switch route {
        case .shieldedToCore: return .withdrawal
        case .shieldedToPlatform: return .unshield
        case .shieldedToShielded: return .transfer
        case .coreToCore, .coreToShielded, .platformToPlatform, .platformToCore, .platformToShielded, nil: return nil
        }
    }

    /// The notes a Shielded → Core withdrawal would select from, for
    /// `contactNetworkFeeCredits`; nil off that route or while they aren't
    /// ready. Refreshed with the ceiling.
    private var shieldedWithdrawalNoteValues: [UInt64]?

    /// Recomputes `shieldedSpendCeilingCredits` (and the withdrawal notes)
    /// from the current note set. Cached rather than computed per keystroke —
    /// it reads SwiftData.
    private func refreshShieldedSpendCeiling() {
        shieldedWithdrawalNoteValues = route == .shieldedToCore
            ? ShieldedTransferCoordinator.withdrawalNoteValues() : nil
        guard let feeKind = shieldedFeeKind(for: route) else {
            shieldedSpendCeilingCredits = nil
            return
        }
        shieldedSpendCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: feeKind)
    }

    // MARK: - Destination classification

    /// Forwards to `DashAddressClassifier` — the single wire-form decoder,
    /// shared with the QR scan gate (which classifies off-main).
    static func classify(_ text: String) -> DestinationKind? {
        switch DashAddressClassifier.classify(text) {
        case .core: return .core
        case .platform: return .platform
        case .shielded(let raw43): return .shielded(raw43: raw43)
        case nil: return nil
        }
    }

    /// The trimmed entered address (what execution should use).
    var trimmedAddress: String {
        addressText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when there's enough text to judge and it doesn't decode to any
    /// known address form — drives the inline error label.
    var showsInvalidAddress: Bool {
        destination == nil && trimmedAddress.count >= 20
    }

    private func destinationDidChange() {
        endSendHandOff()
        #if DASHPAY
        // A contact send has no address. Its destination was set outright by
        // `setContactRecipient`, so it must not be re-derived from the empty
        // address field.
        if contactRecipient != nil { return }
        #endif
        let sanitized = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        if sanitized != addressText {
            addressText = sanitized
            return // didSet re-enters with the sanitized text
        }
        let newDestination = Self.classify(addressText)
        guard newDestination != destination else { return }
        destination = newDestination

        // Keep an explicit user pick when it is still legal for the new
        // destination; otherwise derive the source from the destination —
        // the first valid source that has any balance, else the first valid
        // source. `validSources` is ordered by preference, so a shielded
        // address funds itself from the pool rather than from the standing
        // `.core` default (which is legal for it, and would therefore have
        // survived a "keep whatever is selected" rule and silently turned a
        // private transfer into an on-chain shield). A pinned source never
        // moves — an incompatible destination reads back as
        // `pinnedSourceMismatch`.
        let valid = validSources
        if pinnedSource == nil, !valid.isEmpty, !userPickedSource || !valid.contains(source) {
            if let preferred = valid.first(where: { balanceDuffs(of: $0) > 0 }) ?? valid.first,
               preferred != source {
                setSourceWithoutClaimingUserIntent(preferred)
            }
        }
        routeDidChange()
    }

    /// True when the entered address is valid but its type can't be paid
    /// from the pinned source (e.g. a Platform address while sending from
    /// the Transparent balance) — drives the inline mismatch label.
    var pinnedSourceMismatch: Bool {
        pinnedSource != nil && destination != nil && route == nil
    }

    /// Localized name of the pinned source balance, for the mismatch label.
    var pinnedSourceTitle: String {
        // `balanceName` rather than a second copy of the same three strings:
        // simple mode renames the Core balance, and one of these lists would
        // have been forgotten.
        (pinnedSource ?? .core).balanceName
    }

    private func sourceDidChange() {
        endSendHandOff()
        if !isDerivingSource {
            userPickedSource = true
        }
        routeDidChange()
    }

    /// Move the source without recording it as the user's pick, so a later
    /// destination change is still free to re-derive it.
    private func setSourceWithoutClaimingUserIntent(_ network: ChainNetwork) {
        isDerivingSource = true
        defer { isDerivingSource = false }
        source = network
    }

    // MARK: - Contact recipient

    #if DASHPAY
    /// Open this send on a DashPay contact instead of an address. Called by
    /// the contact picker before the next step is pushed; the address step is
    /// skipped, because there is no address to type.
    ///
    /// The destination is assigned rather than parsed — a contact receives at
    /// a DIP-15 Core address — so a contact can be paid from any balance a
    /// Core address can. The source starts on the first of those with funds.
    ///
    /// - Parameters:
    ///   - paymentRecipient: the wallet, identity and network the host
    ///     captured when the contact was chosen; nil when they were not ready,
    ///     which leaves the payment unable to send.
    ///   - transparentOnly: offer only the Transparent balance, for a host that
    ///     has no From step and no withdrawal confirmation (the contact
    ///     profile's Pay).
    func setContactRecipient(
        _ contact: ContactItem,
        paymentRecipient: ContactPaymentRecipient? = nil,
        transparentOnly: Bool = false
    ) {
        contactRecipient = contact
        contactIsTransparentOnly = transparentOnly
        // Every host of the amount step gets the newer snapshots, not just one:
        // `paymentChannelBroken` can change while the step is open. Only
        // `contactRecipient` is replaced — the destination and source stay as
        // set below, so the entered amount (and an exact Max) survive it.
        contactRefresh = NotificationCenter.default
            .publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshContactRecipient() }
        // The lock moves while the step is open: the journal changes, the
        // caught-up Core tip it reads moves (`coreTipHeight`), and the SDK's
        // persister settles a Shielded spend's activity row.
        contactLockRefresh = NotificationCenter.default
            .publisher(for: DashPayWithdrawalStore.didChangeNotification).map { _ in () }
            .merge(with: NotificationCenter.default
                .publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification).map { _ in () })
            .merge(with: SwiftDashSDKSPVCoordinator.shared.$liveSyncedTipHeight
                .removeDuplicates().dropFirst().map { _ in () })
            .merge(with: NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave).map { _ in () })
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.refreshContactPaymentLock() }
        // The caller's snapshot may already be stale — the contact removed or
        // no longer established before any notification reached this step.
        refreshContactRecipient()
        contactPaymentRecipient = paymentRecipient.flatMap {
            $0.identityId == contact.contactIdentityId ? $0 : nil
        }
        // A fresh amount step for a contact whose last payment has an unknown
        // outcome opens already locked — otherwise Back and reselecting the
        // contact would hand back the Send button the lock exists to withhold.
        refreshContactPaymentLock()
        destination = .core
        // Each balance counts by what one contact payment from it can send,
        // so dust neither opens the payment on nor offers a source that pays
        // nothing.
        let plan = Self.contactSourcePlan(
            validSources: Self.contactValidSources(
                hasWalletContext: contactPaymentRecipient != nil,
                transparentOnly: transparentOnly),
            balanceDuffs: { self.contactPayableDuffsOverride?($0) ?? self.contactPayableDuffs(from: $0) })
        contactSources = plan.sources
        contactOffersSourceChoice = plan.offersChoice
        // Not the user's pick, so the From step still reads as a suggestion.
        // The assignment refreshes the route-dependent preflights.
        setSourceWithoutClaimingUserIntent(plan.initialSource)
    }

    /// Re-read the contact from the contacts service: a contact that is gone,
    /// or no longer established, keeps the amount step from sending.
    private func refreshContactRecipient() {
        guard let id = contactRecipient?.contactIdentityId else { return }
        guard let latest = Self.establishedContact(contactLookup(id))
        else {
            if !isContactRecipientGone { isContactRecipientGone = true }
            return
        }
        if isContactRecipientGone { isContactRecipientGone = false }
        // Republished on every save and sync; only a change redraws.
        if contactRecipient != latest { contactRecipient = latest }
    }

    /// The contact if it is still established, or nil. `contactItem(for:)`
    /// also answers with a pending request, which is not a contact to pay.
    /// A broken payment channel is a separate check
    /// (`isContactPaymentUnavailable`), with its own message.
    nonisolated static func establishedContact(_ latest: ContactItem?) -> ContactItem? {
        guard let latest, latest.relationship == .established else { return nil }
        return latest
    }

    /// What one contact payment from `source` can send, for picking the
    /// source before its route's preflights have run: Transparent's
    /// fee-aware spendable amount; for Platform the most the SDK reported one
    /// withdrawal can deliver, or before it has, the balance less the Core
    /// fee; for Shielded the note-priced ceiling (or the balance less a full
    /// bundle's fee) less the Core fee; nothing below the withdrawal floor.
    private func contactPayableDuffs(from source: ChainNetwork) -> UInt64 {
        switch source {
        case .core:
            return coreToCoreSpendableDuffs
        case .platform:
            if let maximum = platformWithdrawableDuffs {
                return maximum * 1000 >= ShieldedTransferCoordinator.contactWithdrawalMinimumCredits ? maximum : 0
            }
            let fee = Self.platformMinimumWithdrawalFeeCredits
            return Self.contactPayableDuffs(envelopeCredits: platformCredits > fee ? platformCredits - fee : 0)
        case .shielded:
            let ceiling = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal)
                ?? ShieldedTransferCoordinator.fullBundleWithdrawalFeeCredits()
                .map { shieldedBalance > $0 ? shieldedBalance - $0 : 0 }
                ?? 0
            return Self.contactPayableDuffs(envelopeCredits: ceiling)
        }
    }

    /// The transition fee of the smallest Platform withdrawal, one input and
    /// no change (`AddressCreditWithdrawalTransition::estimate_min_fee(1, false)`).
    /// Only tells a payable Platform balance from dust before the SDK has
    /// reported a maximum; the payment itself is priced by the SDK.
    nonisolated static let platformMinimumWithdrawalFeeCredits: UInt64 = 400_500_000

    /// What a contact withdrawal can pay out of `credits` it may spend: less
    /// the Core fee added on top, and nothing below the withdrawal floor.
    nonisolated static func contactPayableDuffs(envelopeCredits credits: UInt64) -> UInt64 {
        let coreFee = ShieldedTransferCoordinator.contactCoreFeeCredits
        guard credits >= coreFee,
              credits - coreFee >= ShieldedTransferCoordinator.contactWithdrawalMinimumCredits
        else { return 0 }
        return (credits - coreFee) / 1000
    }

    /// Which balances a contact payment offers, which it opens on, and
    /// whether the From step is shown: the funded valid sources (Transparent
    /// alone when none is), opening on the first, with a choice offered only
    /// when more than one is funded.
    static func contactSourcePlan(
        validSources: [ChainNetwork],
        balanceDuffs: (ChainNetwork) -> UInt64
    ) -> (sources: [ChainNetwork], initialSource: ChainNetwork, offersChoice: Bool) {
        let funded = validSources.filter { balanceDuffs($0) > 0 }
        let sources = funded.isEmpty ? [ChainNetwork.core] : funded
        return (sources, sources[0], sources.count > 1)
    }

    /// Which balances can pay a contact. Transparent pays through
    /// `prepareDashPayPayment`, which derives the contact's address and signs
    /// in one SDK call. Platform pays through a withdrawal to an
    /// address reserved with `reserveContactPaymentAddress` once the payment
    /// is confirmed; without the captured wallet context there is nothing to
    /// check that reservation against, so only Transparent remains — as it
    /// does for a host that offers only Transparent.
    static func contactValidSources(hasWalletContext: Bool, transparentOnly: Bool = false) -> [ChainNetwork] {
        hasWalletContext && !transparentOnly ? [.core, .platform] : [.core]
    }

    /// What the contact intro offers as the balance to spend: the envelope
    /// the Send button is gated on for the selected source, not its raw
    /// balance, so typing the number shown never comes back as insufficient.
    /// Nil while Platform's is unknown: the SDK has not reported a maximum.
    var contactSpendableDuffs: UInt64? {
        switch source {
        case .core:
            return coreToCoreSpendableDuffs
        case .platform:
            return platformWithdrawableDuffs
        case .shielded:
            // Without the note-priced ceiling, `canContinue` falls back to
            // the balance less the worst-case reserve; so does this.
            let ceiling = shieldedSpendCeilingCredits ?? creditsMinusFeeReserve(shieldedBalance)
            return contactShieldedRecipientCredits(withinCeiling: ceiling) / 1000
        }
    }

    /// What a contact can be paid from Shielded out of a spend ceiling: less
    /// the Core fee added on top, and no more than one withdrawal may carry.
    private func contactShieldedRecipientCredits(withinCeiling ceiling: UInt64) -> UInt64 {
        min(ceiling > contactCoreFeeCredits ? ceiling - contactCoreFeeCredits : 0,
            ShieldedTransferCoordinator.contactWithdrawalMaximumCredits)
    }

    /// A Shielded contact payment above what one withdrawal may carry.
    private var exceedsContactShieldedMaximum: Bool {
        route == .shieldedToCore && contactCoreFeeCredits > 0
            && creditsPreview > ShieldedTransferCoordinator.contactWithdrawalMaximumCredits
    }

    /// The Core fee a contact paid from Shielded has added on top
    /// (`ShieldedTransferCoordinator.contactCoreFeeCredits`), so the contact
    /// receives at least the amount entered. Zero for every other send: a
    /// Platform withdrawal adds the Core fee itself (`WithdrawalCoreFee`) and
    /// counts it in the fee the SDK check reports.
    var contactCoreFeeCredits: UInt64 {
        guard paysContact, route == .shieldedToCore else { return 0 }
        return ShieldedTransferCoordinator.contactCoreFeeCredits
    }

    /// The network fee a contact payment from Shielded pays on top of what it
    /// submits: the fee of the
    /// notes Rust's selector would spend on this Shielded withdrawal — or,
    /// while those notes aren't ready, the worst-case fee of a full bundle,
    /// which the selector never exceeds. Nil when not known; the payment can't
    /// continue without it, since it is part of what the confirmation states
    /// and the PIN authorizes.
    var contactNetworkFeeCredits: UInt64? {
        guard paysContact else { return nil }
        switch route {
        case .shieldedToCore:
            let (submitted, overflow) = creditsPreview.addingReportingOverflow(contactCoreFeeCredits)
            guard !overflow else { return nil }
            return ShieldedTransferCoordinator.withdrawalFeeCredits(
                amountCredits: submitted, noteValues: shieldedWithdrawalNoteValues)
        default:
            return nil
        }
    }

    /// The SDK gave up permanently on this contact's DIP-15 payment channel
    /// (`ContactItem.paymentChannelBroken`), so no amount can be sent on it.
    /// Only a fresh contact request from the CONTACT clears the flag.
    ///
    /// The picker refuses to open such a contact; this is what covers a flag
    /// that arrives from a background sync while the amount step is already up.
    var isContactPaymentUnavailable: Bool {
        contactRecipient?.paymentChannelBroken == true || isContactRecipientGone
    }

    /// Shown both on the picker row and in place of the amount validation, so
    /// the two say the same thing.
    static let contactPaymentsUnavailableMessage = String(
        localized: "Payments unavailable — ask them to send you a new contact request.",
        comment: "DashPay: contact whose payment channel could not be built")

    static let contactGoneMessage = String(
        localized: "This contact is not in your contacts any more.",
        comment: "Send to contact: the contact was removed, or another wallet was opened, while the amount step was open")

    // MARK: Contact review

    /// Applies `change` to the review, publishing only when it changed
    /// something: a refused step re-renders nothing.
    private func updateContactReview<T>(_ change: (inout ContactPaymentReview) -> T) -> T {
        var review = contactReview
        let result = change(&review)
        if review != contactReview { contactReview = review }
        return result
    }

    /// The amount step's Send: has the SDK sign the payment of the amount as
    /// it reads now, and opens the review on it with the exact fee. No PIN
    /// prompt and nothing is broadcast; see `sendToContact`.
    /// - Returns: true when the review should open. False when the entry
    ///   cannot be sent or signing failed — the reason, if any, is on
    ///   `amountValidationMessage`.
    func prepareContactReview() async -> Bool {
        // The service's snapshot can be newer than the last change
        // notification this step has handled.
        refreshContactRecipient()
        guard !isPreparingContactPayment, !isSendingToContact,
              let contact = contactRecipient,
              canContinue,
              contactPaymentCanGoOut,
              let duffs = dashDuffsIfRepresentable,
              duffs > 0
        else { return false }
        isPreparingContactPayment = true
        defer { isPreparingContactPayment = false }
        // A review that never closed cleanly leaves its payment behind,
        // holding inputs this one may need: release it first.
        if let leftover = preparedContactPayment {
            preparedContactPayment = nil
            updateContactReview { $0.cancel() }
            await WalletSendService.shared.abandonContactPayment(leftover)
        }
        await pendingContactAbandon?.value
        let spendable = coreToCoreSpendableDuffs
        guard duffs <= spendable else {
            contactSendError = nil
            contactBalanceMissDuffs = duffs
            return false
        }
        contactSendError = nil
        contactBalanceMissDuffs = nil

        guard let capturedRecipient = contactPaymentRecipient else {
            reportContactSendFailure(WalletSendService.contactPaymentUnavailableError())
            return false
        }

        let prepared: WalletSendService.PreparedContactPayment
        do {
            prepared = try await WalletSendService.shared.prepareContactPayment(
                contactIdentityId: contact.contactIdentityId,
                amount: duffs,
                recipient: capturedRecipient)
        } catch {
            reportContactSendFailure(error)
            return false
        }
        // Signing took long enough for the contact to go, another wallet to
        // open, a resync to start, or the amount step to close; a
        // payment that could not go out, or has no step to review it on, is
        // released instead of shown.
        refreshContactRecipient()
        guard isContactAmountStepVisible,
              contactRecipient?.contactIdentityId == prepared.contactIdentityId,
              contactPaymentCanGoOut,
              updateContactReview({
                  $0.begin(duffs: prepared.amount, feeDuffs: prepared.fee, totalDuffs: prepared.total)
              })
        else {
            await WalletSendService.shared.abandonContactPayment(prepared)
            return false
        }
        preparedContactPayment = prepared
        contactReviewID &+= 1
        return true
    }

    /// The reviewed amount in fiat, at today's rate — a reading for the
    /// review, not an amount that is sent.
    var contactReviewFiatText: String? {
        contactReviewDuffs.map { CurrencyExchanger.shared.fiatAmountString(for: $0.dashAmount) }
    }

    /// The review's Send. From here the step counts as sending: the review is
    /// still closing, and the broadcast only starts once it has
    /// (`sendToContact`, called by the host).
    ///
    /// - Returns: whether the review was confirmed. The contact can go away
    ///   while the review is open; the review's Send is disabled then, and a
    ///   tap that raced it confirms nothing.
    @discardableResult
    func confirmContactReview() -> Bool {
        // The service's snapshot can be newer than the last change
        // notification this step has handled.
        refreshContactRecipient()
        // The same condition that disables the review's Send.
        guard contactUnavailableMessage == nil else { return false }
        updateContactReview { $0.confirm() }
        return isSendingToContact
    }

    /// `contactUnavailableMessage` read from the contacts service now rather
    /// than at the last change notification: the withdrawal confirmation's
    /// Confirm and Try again ask this before they start.
    func recheckContactAvailability() -> String? {
        refreshContactRecipient()
        return contactUnavailableMessage
    }

    /// Why this contact cannot be paid right now, or nil. Shown on the amount
    /// step and in the open review, which disables its Send meanwhile.
    var contactUnavailableMessage: String? {
        if isContactRecipientGone { return Self.contactGoneMessage }
        if isContactPaymentUnavailable { return Self.contactPaymentsUnavailableMessage }
        // Nothing to bind the payment to: Send would only be refused.
        if contactRecipient != nil && contactPaymentRecipient == nil {
            return WalletSendService.contactContextChangedMessage
        }
        return nil
    }

    /// Whether the contact amount step is on screen; see
    /// `contactAmountStepDidDisappear`.
    private var isContactAmountStepVisible = true

    func contactAmountStepDidAppear() {
        isContactAmountStepVisible = true
        refreshContactPaymentLock()
    }

    /// The amount step left the screen (not merely covered by the PIN prompt
    /// or the review). An unsent signed payment is released, and one still
    /// being signed is released when signing returns.
    func contactAmountStepDidDisappear() {
        isContactAmountStepVisible = false
        cancelContactReview()
    }

    /// What must hold for a contact payment to be signed or broadcast,
    /// independent of the amount. The unknown-outcome, unavailable-contact
    /// and sync messages explain each on the amount step.
    private var contactPaymentCanGoOut: Bool {
        !contactSendOutcomeIsUnknown
            && !isContactPaymentUnavailable
            && route == .coreToCore
            && !isBlockedBySync
    }

    /// The review closed without Send: the signed payment is abandoned, which
    /// releases its inputs and the contact's address.
    /// - Parameter id: the review that closed; a stale close (an older
    ///   review whose dismissal landed after the next one opened) does
    ///   nothing. Nil closes whatever is open.
    func cancelContactReview(id: Int? = nil) {
        if let id, id != contactReviewID { return }
        updateContactReview { $0.cancel() }
        guard !isSendingToContact, let prepared = preparedContactPayment else { return }
        preparedContactPayment = nil
        let previous = pendingContactAbandon
        pendingContactAbandon = Task {
            await previous?.value
            await WalletSendService.shared.abandonContactPayment(prepared)
        }
    }

    /// Set when a payment to this contact came back with an unknown outcome,
    /// here or on an earlier amount step this session
    /// (`WalletSendService.unknownContactPaymentOutcomes`). The send may have
    /// happened, so it must not be offered again.
    @Published private(set) var contactSendOutcomeIsUnknown = false
    /// The lock is only an earlier payment past its window, which may still
    /// be paid out: the user may choose to pay again once told so.
    @Published private(set) var contactPriorPaymentAwaitsDecision = false

    static let contactPriorPaymentMayArriveMessage = String(
        localized: "An earlier payment to this contact could not be confirmed and may still arrive. Check with your contact before paying again.",
        comment: "Send › paying a DashPay contact: notice under the amount when the outcome of an earlier payment to this contact is still unknown.")

    private func refreshContactPaymentLock() {
        guard let id = contactRecipient?.contactIdentityId else { return }
        let lock = WalletSendService.shared.contactPaymentLockState(
            contactIdentityId: id, recipient: contactPaymentRecipient)
        if contactSendOutcomeIsUnknown != (lock != .none) { contactSendOutcomeIsUnknown = lock != .none }
        if contactPriorPaymentAwaitsDecision != (lock == .awaitingDecision) {
            contactPriorPaymentAwaitsDecision = lock == .awaitingDecision
        }
    }

    /// The user's informed choice to pay again despite the earlier payment
    /// whose outcome is unknown.
    func payAgainDespiteUnconfirmedPayment() {
        guard contactPriorPaymentAwaitsDecision, let recipient = contactPaymentRecipient else { return }
        do {
            _ = try WalletSendService.shared.releaseAgedContactPayments(recipient)
        } catch {
            contactSendError = error.localizedDescription
        }
        refreshContactPaymentLock()
    }

    static let contactSendUnknownOutcomeMessage = String(
        localized: "We couldn't confirm whether this payment went through. Don't send it again — wait for the wallet to finish synchronizing and check your history.",
        comment: "Send to contact: the broadcast outcome is unknown")

    /// The details screen of a payment `sendToContact` just broadcast (see
    /// `TxDetailModel(txidWire:)`), resolved here rather than in a view.
    func sentContactPaymentDetails(txidWire: Data) -> TxDetailModel {
        TxDetailModel(txidWire: txidWire)
    }

    /// Ask for the PIN, then broadcast the reviewed contact payment.
    ///
    /// The payment was signed before the review opened
    /// (`prepareContactReview`), so the amount and fee the review showed are
    /// the ones that leave the wallet; a cancelled prompt releases the payment
    /// and sends nothing. It is the only route
    /// the amount step executes itself rather than handing on to the L1
    /// payment processor or `SendConfirmSheet`; a Platform- or Shielded-funded
    /// contact payment is a withdrawal, which `SendConfirmSheet` executes like
    /// any other.
    ///
    /// Sends once `confirmContactReview` committed the review — never the
    /// entry read again. No balance check here: the payment's inputs were
    /// selected and reserved when it was signed.
    ///
    /// - Returns: the payment's wire-order txid on success; `nil` when it
    ///   failed, with the reason on `amountValidationMessage`.
    func sendToContact() async -> Data? {
        let txid = await broadcastReviewedContactPayment()
        // A payment known not to have gone out hands the step back with its
        // reason. An unknown outcome keeps it: the payment may have been sent.
        if txid == nil, !isSendingToContact, !contactSendOutcomeIsUnknown { endSendHandOff() }
        return txid
    }

    private func broadcastReviewedContactPayment() async -> Data? {
        // Taking the review spends it: a second call finds nothing to send.
        guard let duffs = updateContactReview({ $0.take() }) else { return nil }
        defer { updateContactReview { $0.finish() } }
        // The service's snapshot can be newer than the last change
        // notification this step has handled.
        refreshContactRecipient()
        guard let prepared = preparedContactPayment else { return nil }
        preparedContactPayment = nil
        // The contact went, or another wallet opened, while the review was up;
        // the unavailable-contact and unknown-outcome messages explain it.
        // A wallet that started resyncing while the review was up has inputs
        // it cannot vouch for; the sync note says so.
        guard contactRecipient?.contactIdentityId == prepared.contactIdentityId,
              contactPaymentCanGoOut,
              prepared.amount == duffs
        else {
            await WalletSendService.shared.abandonContactPayment(prepared)
            return nil
        }
        contactSendError = nil
        contactBalanceMissDuffs = nil
        // The payment goes out from here; a review refused above sent nothing.
        sendWasHandedOff()

        do {
            // The PIN prompt comes inside the broadcast and can stay up for a
            // while: the same checks run again once it is answered.
            let txid = try await WalletSendService.shared.broadcastContactPayment(
                prepared, contact: contactRecipient,
                stillWanted: { [weak self] in
                    guard let self else { return false }
                    self.refreshContactRecipient()
                    return self.contactRecipient?.contactIdentityId == prepared.contactIdentityId
                        && self.contactPaymentCanGoOut
                })
            // Project the freshly recorded Sent entry to SwiftData right away
            // — the entry lives only in Rust memory until a projection runs,
            // and an app kill before one would lose it permanently (the SDK
            // cannot re-derive sent history).
            SwiftDashSDKContactsService.shared.refreshPaymentsProjection()
            // The rate at send time, so the details shown next carry the
            // payment's fiat value; Home would stamp it only once it lists
            // the row.
            Tx.shared.updateRateIfNeeded(txHashData: txid, date: Date())
            return txid
        } catch is WalletSendService.ContactPaymentWithdrawn {
            // The unavailable-contact, unknown-outcome and sync messages say why.
            return nil
        } catch {
            reportContactSendFailure(error)
            return nil
        }
    }

    /// A failed prepare or broadcast, on the amount step. A cancelled PIN
    /// prompt is not an error and leaves the step clear.
    private func reportContactSendFailure(_ error: Error) {
        let nsError = error as NSError
        if !WalletSendService.isAuthenticationCancelledError(nsError) {
            contactSendError = error.localizedDescription
        }
        // An ambiguous broadcast is terminal, not a failure to retry: the
        // request may well have reached the network and only its response
        // was lost. Leaving the button live invites a second, duplicate
        // payment for a spend that already happened, which no later
        // correction can undo. The message already says to wait for
        // synchronization rather than resend; this makes the screen agree
        // with it.
        if WalletSendService.isBroadcastUnknownError(nsError) {
            contactSendOutcomeIsUnknown = true
            contactPriorPaymentAwaitsDecision = false
        }
    }
    #endif

    // MARK: - Sources & route

    /// Which balances can fund a send to the entered destination.
    /// Core addresses can be paid from any bucket; Platform addresses from
    /// Platform credits or the shielded pool (there is no external
    /// core → platform funding); shielded addresses from any bucket — the
    /// pool (`shieldedTransfer`), the Core balance (asset-lock shield), or
    /// Platform credits (`shieldedShieldToRecipient`).
    var validSources: [ChainNetwork] {
        #if DASHPAY
        if contactRecipient != nil { return contactSources }
        #endif
        switch destination {
        case .core: return [.core, .platform, .shielded]
        case .platform: return [.platform, .shielded]
        case .shielded: return [.shielded, .core, .platform]
        case nil: return []
        }
    }

    var route: Route? {
        #if DASHPAY
        // A source `contactSources` withholds is not a route this flow
        // can execute; the rest map like any Core destination.
        if contactRecipient != nil, !validSources.contains(source) { return nil }
        #endif
        guard let destination else { return nil }
        switch (source, destination) {
        case (.core, .core): return .coreToCore
        case (.core, .shielded): return .coreToShielded
        case (.platform, .platform): return .platformToPlatform
        case (.platform, .core): return .platformToCore
        case (.platform, .shielded): return .platformToShielded
        case (.shielded, .core): return .shieldedToCore
        case (.shielded, .platform): return .shieldedToPlatform
        case (.shielded, .shielded): return .shieldedToShielded
        default: return nil
        }
    }

    /// Refreshes route-dependent async state — the Platform → Core route
    /// needs the most one withdrawal can carry (for Max), Platform →
    /// Shielded the shield-capacity preflight.
    private func routeDidChange() {
        clearShieldedMaxSelection()
        refreshShieldedSpendCeiling()
        refreshWithdrawalPreflight()
        refreshShieldPreflight()
    }

    private func refreshWithdrawalPreflight() {
        guard route == .platformToCore else {
            preflightTask?.cancel()
            preflightTask = nil
            return
        }
        guard preflightTask == nil else { return }
        let balance = platformCredits
        withdrawalMaxProbeBalance = balance
        let amount = PlatformWithdrawalAmountPolicy.maxProbeCredits
        withdrawalMaxProbe = .asking
        preflightTask = Task { [weak self] in
            let result = try? await PlatformWithdrawalAmountCheck.preflight(recipientCredits: amount)
            guard let self, !Task.isCancelled else { return }
            self.withdrawalMaxProbe = result.map { .answered($0) } ?? .failed
            self.preflightTask = nil
            if self.withdrawalMaxNotice != nil {
                self.updateWithdrawalMaxNotice(to: PlatformWithdrawalAmountPolicy.maxNoticeAfterProbe(
                    probe: self.withdrawalMaxProbe,
                    amountState: self.withdrawalAmountState,
                    noReasonMessage: InternalTransferViewModel.feeReserveExceedsBalanceMessage(self.source),
                    unavailableMessage: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage))
            }
        }
    }

    private func refreshShieldPreflight() {
        guard route == .platformToShielded else {
            shieldPreflightTask?.cancel()
            shieldPreflightTask = nil
            return
        }
        guard shieldPreflightTask == nil else { return }
        // Fail closed while resolving: a preflight only starts when the
        // cached capacity is suspect (route entry, balance change, Max
        // retry), so clear it rather than let `canContinue` accept a stale
        // ceiling — the same contract as the internal-transfer sibling.
        platformShieldCapacity = nil
        shieldPreflightFailed = false
        shieldPreflightTask = Task { [weak self] in
            let result = try? await PlatformAddressSyncCoordinator.shared.preflightShield()
            guard let self, !Task.isCancelled else { return }
            self.platformShieldCapacity = result.map(PlatformShieldCapacity.init)
            self.shieldPreflightFailed = result == nil
            self.shieldPreflightTask = nil
            // A Max tapped mid-flight parked a preflight notice; resolve it
            // rather than leave a "checking…" (or stale failure) up after
            // the outcome is known. The user re-taps Max for the fresh
            // ceiling — the amount is never auto-filled from a background
            // completion.
            let preflightNotices = [
                InternalTransferViewModel.platformShieldPreflightLoadingMessage,
                InternalTransferViewModel.platformShieldPreflightUnavailableMessage,
            ]
            if let notice = self.shieldedMaxNotice, preflightNotices.contains(notice) {
                self.shieldedMaxNotice = result == nil
                    ? InternalTransferViewModel.platformShieldPreflightUnavailableMessage
                    : nil
            }
        }
    }

    /// A fresh Platform balance can change shield capacity — re-run the
    /// preflight (clearing the cached capacity, so validation fails closed
    /// until the new ceiling lands) so validation and Max track it. (The
    /// coordinator revalidates against a live preflight at confirm time
    /// regardless.)
    private func restartShieldPreflightOnBalanceChange() {
        guard route == .platformToShielded else { return }
        shieldPreflightTask?.cancel()
        shieldPreflightTask = nil
        refreshShieldPreflight()
    }

    // MARK: - Clipboard

    struct ClipboardSuggestion: Equatable {
        let address: String
        let kind: DestinationKind
    }

    /// Only a visible address form registers for automatic reads. This model
    /// also exists behind Receive/Internal and is reused by later send steps.
    ///
    /// `token` identifies the registering form. Reads run while at least one
    /// registration stands, so a form being removed can never switch off the
    /// monitoring another form just switched on.
    func setClipboardMonitoring(_ enabled: Bool, token: UUID) {
        let wasMonitoring = !clipboardMonitors.isEmpty
        if enabled {
            clipboardMonitors.insert(token)
        } else {
            clipboardMonitors.remove(token)
        }

        if !clipboardMonitors.isEmpty {
            refreshClipboardSuggestion()
        } else if wasMonitoring {
            clipboardSuggestion = nil
            appliesClipboardSuggestionWhenAvailable = false
        }
    }

    /// The "Send to Address" shortcut: fill the address field from the
    /// clipboard as soon as a permitted read runs. The host calls this on
    /// appearance, before the form has registered, so the intent waits for
    /// that first read instead of being spent on a read that cannot happen.
    func applyClipboardSuggestionWhenAvailable() {
        appliesClipboardSuggestionWhenAvailable = true
        refreshClipboardSuggestion()
    }

    /// Refreshes when a host becomes visible or the clipboard changes. Both
    /// the form registration and the host's permission must allow the read.
    func refreshClipboardSuggestion() {
        guard !clipboardMonitors.isEmpty, isClipboardReadAllowed() else {
            // Not allowed to read is also not allowed to keep offering what an
            // earlier read found: the pasteboard may have changed since, and
            // the chip must not outlive the screen that produced it.
            clipboardSuggestion = nil
            return
        }

        if let raw = UIPasteboard.general.string {
            clipboardSuggestion = Self.detect(in: raw)
        } else {
            clipboardSuggestion = nil
        }

        guard appliesClipboardSuggestionWhenAvailable else { return }
        // Spent by the first permitted read, whatever it found — a denied
        // prompt or an empty clipboard has no retry to wait for.
        appliesClipboardSuggestionWhenAvailable = false
        // An explicit prefill (a scan-routed address, applied on load) wins
        // over the clipboard, as it did when both ran in `viewDidLoad`.
        guard trimmedAddress.isEmpty else { return }
        useClipboardSuggestion()
    }

    func useClipboardSuggestion() {
        guard let suggestion = clipboardSuggestion else { return }
        addressText = suggestion.address
    }

    static func detect(in raw: String) -> ClipboardSuggestion? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        // A copied payment link is a payment, not prose to pick an address
        // out of: only text that is one link the scanner would accept, whose
        // recipient may be paid alone and that names no merchant request to
        // fetch first, suggests that recipient.
        if ParsedPaymentURI.textMentionsPaymentLink(trimmed) {
            // Read whole first, as the pasteboard reader does: trimming must
            // not turn a refused link into a payable one.
            let whole = ParsedPaymentURI.parse(paymentString: trimmed)
            if whole.hasExplicitScheme,
               !whole.isValidDashPaymentIntent || Self.refusesAddressOnly(whole) || whole.rURL != nil {
                return nil
            }
            guard let link = ParsedPaymentURI.soleLink(in: trimmed) else { return nil }
            let parsed = ParsedPaymentURI.parse(paymentString: link)
            guard parsed.isValidDashPaymentIntent, !Self.refusesAddressOnly(parsed), parsed.rURL == nil,
                  let address = parsed.address, let kind = classify(address) else { return nil }
            return ClipboardSuggestion(address: address, kind: kind)
        }

        for candidate in trimmed.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            let word = String(candidate)
            if let kind = classify(word) {
                return ClipboardSuggestion(address: word, kind: kind)
            }
        }
        return nil
    }

    /// A payment URI whose address may not be paid on its own: an unmet or
    /// unknown requirement, an unpayable amount, a required request or amount.
    static func refusesAddressOnly(_ parsed: ParsedPaymentURI) -> Bool {
        parsed.refusesAddressAlone || parsed.requiresAmount
    }

    /// The address a scanned input would put in the address field, or nil for
    /// one this form cannot hold.
    ///
    /// A BIP70 payment request is the nil case: it carries a fetched
    /// confirmation instead of an address, and belongs to the classic payment
    /// processor. Callers that open this screen for a scan check first —
    /// otherwise the scan lands on an empty form.
    static func scannedAddress(in paymentInput: DWPaymentInput) -> String? {
        // A verified payment request first, before anything is read out of the
        // input: its outputs and acknowledgment are the merchant's, and only
        // the classic processor honours them. Everything reachable from here
        // is merchant-controlled text — a memo or fallback line that happens to
        // classify as an address would otherwise become the destination, and
        // the form would pay it INSTEAD of the confirmed payment output.
        guard paymentInput.bip70Confirmation == nil else { return nil }
        // A required amount is prefilled; any other requirement this form
        // cannot meet fills nothing.
        if paymentInput.parsedURI?.refusesAddressAlone == true { return nil }
        if let address = paymentInput.parsedURI?.address, !address.isEmpty {
            return address
        }
        if let raw = paymentInput.userDetails, classify(raw) != nil {
            return raw
        }
        return nil
    }

    /// Scanned QR → address text. The classifier decides what it is; a
    /// BIP21 `dash:` URI contributes its address (and its amount when the
    /// screen's amount is still untouched).
    @discardableResult
    func ingestScannedInput(_ paymentInput: DWPaymentInput) -> Bool {
        guard let address = Self.scannedAddress(in: paymentInput) else { return false }
        prefill(address: address, amountDuffs: paymentInput.parsedURI?.amount ?? 0,
                requiresAmount: paymentInput.parsedURI?.requiresAmount ?? false)
        return true
    }

    /// Every scan entry point fills the form here, so each reads back
    /// exactly the scanned duffs. An optional amount does not replace one
    /// already entered; an invoice's required amount always does, so a
    /// rescan never pairs its recipient with an earlier amount.
    func prefill(address: String, amountDuffs: UInt64, requiresAmount: Bool = false) {
        // Max was chosen for the previous recipient: a scan starts the amount
        // afresh rather than carry a full-balance choice to a new one. Read
        // first — a new destination can drop the selection but not its text.
        let hadMax = maxAmountDuffs != nil || isFullShieldedSweep
        addressText = address
        clearShieldedMaxSelection()
        if hadMax { amountText = "" }
        if requiresAmount {
            unit = .dash
            amountText = amountDuffs > 0 ? Self.editorText(duffs: amountDuffs) : ""
            invoiceAmountDuffs = amountDuffs > 0 ? amountDuffs : nil
        } else if amountDuffs > 0, dashDuffsUnsigned == 0 {
            unit = .dash
            amountText = Self.editorText(duffs: amountDuffs)
            invoiceAmountDuffs = amountDuffs
        }
    }

    /// A scanned amount as editor text that `rawTypedDecimal` reads back
    /// exactly: Latin digits, no grouping, and the decimal separator it
    /// accepts. Locale formatting can add grouping or other digits.
    static func editorText(duffs: UInt64) -> String {
        let text = NSDecimalNumber(decimal: Decimal(duffs) / Decimal(100_000_000)).stringValue
        return Locale.current.decimalSeparator == "," ? text.replacingOccurrences(of: ".", with: ",") : text
    }

    // MARK: - Amount

    /// The raw numeric value the user has typed, locale comma normalised.
    private var rawTypedDecimal: Decimal {
        let sanitized = amountText.replacingOccurrences(of: ",", with: ".")
        return Decimal(string: sanitized, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    var parsedDashAmount: Decimal {
        if isCoreShieldedDrain {
            guard let credits = coreShieldedDrainConfirmation?.estimatedRecipientCredits else { return 0 }
            return Decimal(credits) / Decimal(100_000_000_000 as UInt64)
        }
        if let maxAmountDuffs {
            return maxAmountDuffs.dashAmount
        }
        if let invoiceAmountDuffs {
            return invoiceAmountDuffs.dashAmount
        }
        let raw = rawTypedDecimal
        switch unit {
        case .dash:
            return raw
        case .fiat:
            guard raw > 0 else { return 0 }
            return (try? CurrencyExchanger.shared.convertToDash(amount: raw, currency: App.fiatCurrency)) ?? 0
        }
    }

    var dashDuffs: Int64 {
        Int64(parsedDashAmount.plainDashAmount)
    }

    var dashDuffsUnsigned: UInt64 {
        parsedDashAmount.plainDashAmount
    }

    /// The entered amount in duffs, or `nil` when it does not fit in `UInt64`.
    ///
    /// `plainDashAmount` scales by the duff factor and then takes
    /// `uint64Value`, which does not report a value that no longer fits — it
    /// wraps. An amount above `UInt64.max` duffs therefore arrives as a small
    /// number that passes an affordability check and is spent. Every gate on
    /// an amount the user typed should ask this instead.
    var dashDuffsIfRepresentable: UInt64? {
        let scaled = (parsedDashAmount * .duffs).whole
        guard scaled >= 0, scaled <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: scaled).uint64Value
    }

    /// Credit amount handed to the SDK, aligned to duff precision (1 duff =
    /// 1000 credits) — same rationale as the internal transfer's.
    var creditsPreview: UInt64 {
        if isFullShieldedSweep, let shieldedSweepAmountCredits {
            return shieldedSweepAmountCredits
        }
        return Self.credits(fromDuffs: dashDuffsUnsigned)
    }

    /// Saturates instead of wrapping: an amount too large to count in credits
    /// fails every balance and cap check rather than becoming a small one.
    nonisolated static func credits(fromDuffs duffs: UInt64) -> UInt64 {
        let (credits, overflow) = duffs.multipliedReportingOverflow(by: 1000)
        return overflow ? .max : credits
    }

    var fiatAmountString: String {
        CurrencyExchanger.shared.fiatAmountString(for: parsedDashAmount)
    }

    var fiatCurrencyCode: String {
        App.fiatCurrency
    }

    // MARK: - Balance cards

    var coreBalanceFormatted: String {
        InternalTransferViewModel.cardBalanceString(duffs: coreBalanceDuffs)
    }

    var platformCreditsFormatted: String {
        guard platformBalanceState.isAvailable else { return "—" }
        return InternalTransferViewModel.cardBalanceString(duffs: platformCredits / 1000)
    }

    var shieldedBalanceFormatted: String {
        guard shieldedBalanceState.isAvailable else { return "—" }
        return InternalTransferViewModel.cardBalanceString(duffs: shieldedBalance / 1000)
    }

    /// A source's balance normalised to duffs, for the "first source with
    /// funds" auto-pick.
    private func balanceDuffs(of network: ChainNetwork) -> UInt64 {
        switch network {
        case .core: return coreBalanceDuffs
        case .platform: return platformCredits / 1000
        case .shielded: return shieldedBalance / 1000
        }
    }

    // MARK: - Validation

    /// Fixed selection reserve mirrored from the internal transfer (Rust
    /// `FEE_RESERVE_CREDITS`) — see `InternalTransferViewModel`.
    private static let shieldSelectionReserveCredits: UInt64 = 1_000_000_000

    /// Conservative Platform credit-transfer fee headroom, matching the
    /// "Max fee: ~0.001 DASH" the transfer executor states (0.001 DASH =
    /// 1e8 credits). The metered fee is deducted from the source balance on
    /// top of the sent amount.
    static let platformTransferFeeReserveCredits: UInt64 = 100_000_000

    /// Fee/selection headroom (credits) the route requires ON TOP of the
    /// amount. `nil` = requirement unavailable → callers fail closed.
    private var feeReserveCredits: UInt64? {
        switch route {
        case .coreToCore, .coreToShielded, .platformToCore, .platformToShielded, nil:
            // L1 send fees are handled by the payment processor; the
            // asset-lock shield's pool fee is duff-denominated and enforced
            // in the route branches (`canContinue`, Max) directly, mirroring
            // the internal transfer; the platform withdrawal's fees are
            // checked by the SDK's amount preflight; the platform
            // shield's headroom is governed by the SDK preflight
            // (`platformShieldCapacity`) in its route branches.
            return 0
        case .platformToPlatform:
            return Self.platformTransferFeeReserveCredits
        case .shieldedToCore:
            // Worst-case note selection for a bundle the size limit actually
            // admits, and the Core fee — same as the internal transfer's reserve.
            return InternalTransferViewModel.shieldedWithdrawalFeeCredits(
                numActions: ShieldedActionBudget.maxActionsPerTransition)
        case .shieldedToPlatform:
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
                kind: .unshield,
                numActions: ShieldedActionBudget.maxActionsPerTransition)
        case .shieldedToShielded:
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
                kind: .transfer,
                numActions: ShieldedActionBudget.maxActionsPerTransition)
        }
    }

    private func creditsMinusFeeReserve(_ balanceCredits: UInt64) -> UInt64 {
        guard let fee = feeReserveCredits else { return 0 }
        return TransferSpendAmountPolicy.spendableCredits(
            balanceCredits: balanceCredits,
            feeReserveCredits: fee)
    }

    /// The most one Platform → Core withdrawal can carry, in duffs: the
    /// latest maximum the SDK's amount planner reported; `nil` until it
    /// reported one.
    var platformWithdrawableDuffs: UInt64? {
        PlatformWithdrawalAmountPolicy.latestMaximumDuffs(
            probe: withdrawalMaxProbe, amountState: withdrawalAmountState)
    }

    /// Tells the amount checker what is on screen. Runs after every published
    /// change, so the amount, the unit, the fiat rate, the route and the
    /// Platform balance all reach it; an unchanged request is left alone.
    private func syncWithdrawalAmountCheck() {
        #if DEBUG
        if isPreviewInstance { return }
        #endif
        // Max was asked about another balance: ask again.
        if route == .platformToCore, preflightTask == nil,
           let asked = withdrawalMaxProbeBalance, asked != platformCredits {
            withdrawalMaxProbe = .idle
            refreshWithdrawalPreflight()
        }
        let credits = creditsPreview
        // Whether the balance covers the amount is the SDK's call: it reads
        // the balances on chain, and the figure held here can be behind.
        guard route == .platformToCore, credits > 0 else {
            withdrawalAmountChecker.update(nil)
            return
        }
        withdrawalAmountChecker.update(
            .init(amountCredits: credits, balanceCredits: platformCredits))
    }

    /// A contact paid from Platform or Shielded below the withdrawal floor
    /// (`ShieldedTransferCoordinator.contactWithdrawalMinimumCredits`).
    private var isBelowContactWithdrawalMinimum: Bool {
        paysContact
            && (route == .platformToCore || route == .shieldedToCore)
            && creditsPreview < ShieldedTransferCoordinator.contactWithdrawalMinimumCredits
    }

    var paysContact: Bool {
        #if DASHPAY
        return contactRecipient != nil
        #else
        return false
        #endif
    }

    /// Only Core-funded routes during a restored wallet's first sync block,
    /// and every contact payment: its address is reserved by the payments the
    /// wallet has found so far.
    var isBlockedBySync: Bool {
        guard let route else { return false }
        switch route {
        case .coreToCore, .coreToShielded:
            break
        default:
            guard paysContact else { return false }
        }
        return WalletSendService.isBlockedByInitialRestoreSync(
            isResyncingWallet: DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet,
            isChainSynced: isChainSynced)
    }

    private var hasUnavailableSourceBalance: Bool {
        ((source == .shielded && !shieldedBalanceState.isAvailable)
            || (source == .platform && !platformBalanceState.isAvailable))
    }

    /// Set from the moment a send of this step goes out (a contact payment's
    /// broadcast, the L1 payment processor's confirm, or `SendConfirmSheet`
    /// finishing) until it is known to have sent nothing, the entry changes,
    /// or the amount step is opened again. That send spends the balance the
    /// amount was checked against, and this step can be on screen meanwhile:
    /// while a sheet over it closes, or before the success screen opens.
    @Published private(set) var isSendHandedOff = false
    /// The wallet and network the handed-off send spends.
    private var handOffWalletContext: ActiveWalletContext?
    /// Reads the active wallet and network; a test replaces it.
    var activeWalletContext: () -> ActiveWalletContext = { .current }

    /// A send of the amount on screen went out: the amount is no longer judged
    /// against the balance it is spending.
    func sendWasHandedOff() {
        guard !isSendHandedOff else { return }
        DWLogger.log("Send: handed off, the balance check stops until it is known unsent or the entry changes")
        isSendHandedOff = true
        handOffWalletContext = activeWalletContext()
    }

    /// A send from a form its host keeps left as sent (it went out, or may
    /// have): its recipient and amount are not offered again.
    func clearAfterSend() {
        DWLogger.log("Send: the kept form is cleared after its send left as sent")
        amountText = "0"
        addressText = ""
    }

    /// The send is known to have sent nothing, the entry changed, or the
    /// amount step opens for a new send: the amount is judged again.
    func endSendHandOff() {
        guard isSendHandedOff else { return }
        DWLogger.log("Send: hand-off ended, the balance check resumes")
        isSendHandedOff = false
    }

    /// Inline explanation for an amount rejected before Confirm. Keep zero
    /// quiet until the user types.
    var amountValidationMessage: String? {
        #if DASHPAY
        // Independent of the amount: a contact that is gone, or a channel that
        // can never carry a payment.
        if let contactUnavailableMessage { return contactUnavailableMessage }
        // Ahead of `contactSendError`, and NOT cleared when the amount
        // changes: an unknown outcome disables this screen for good, so the
        // reason has to outlive the next keystroke or the button reads as
        // dead for no stated reason.
        if contactSendOutcomeIsUnknown {
            return contactPriorPaymentAwaitsDecision
                ? Self.contactPriorPaymentMayArriveMessage : Self.contactSendUnknownOutcomeMessage
        }
        if let contactBalanceMissMessage { return contactBalanceMissMessage }
        if let contactSendError { return contactSendError }
        #endif
        if isCoreShieldedDrain {
            if coreDrainMax.isCompleted { return nil }
            if !isChainSynced {
                return CoreShieldedDrainService.ServiceError.requiresSync.localizedDescription
            }
            // An estimate's note is drawn in the secondary slot, not as an error.
            if coreShieldedDrainConfirmation != nil { return nil }
        }
        // Survives the selection: a wallet or network change drops Max and
        // leaves this to say why.
        if let notice = coreDrainMax.notice { return notice }
        if let shieldedMaxNotice { return shieldedMaxNotice }
        // Before the first `dashDuffsUnsigned` read: that value wraps above
        // `UInt64.max` duffs, and a wrapped amount can pass the checks below
        // silently while `canContinue` refuses it. Only the too-large case —
        // `dashDuffsIfRepresentable` also rejects negatives, which are not this.
        if (parsedDashAmount * .duffs).whole > Decimal(UInt64.max) {
            return String(localized: "The amount is too large to transfer.",
                comment: "Send › Amount step: error under the amount when it is larger than any amount the wallet can transfer.")
        }
        guard dashDuffsUnsigned > 0, let route else { return nil }
        if isBelowContactWithdrawalMinimum {
            return String.localizedStringWithFormat(
                String(localized: "Enter at least %@ DASH",
                    comment: "Send › paying a DashPay contact: error under the amount when it is below the smallest payment the Platform or Shielded balance can send. %@ = the minimum, a number of Dash."),
                (ShieldedTransferCoordinator.contactWithdrawalMinimumCredits / 1000).dashAmount
                    .formattedDashAmountWithoutCurrencySymbol)
        }
        if hasUnavailableSourceBalance {
            return String(localized: "Balance unavailable", comment: "Send › Amount step: error under the amount when the balance of the selected source is not known yet.")
        }

        // The Core → Shielded pool fee rides on top of the amount, so there
        // is no route minimum — but without the estimate the lock value
        // cannot be derived, so fail closed before Confirm.
        if route == .coreToShielded,
           CoreToShieldedAmountPolicy.currentPoolFeeDuffs == nil {
            return Self.feeEstimateUnavailableMessage
        }

        // A handed-off send is spending the balance this would judge against.
        if isSendHandedOff { return nil }
        if let message = insufficientBalanceMessage { return message }
        // A Shielded contact payment can't continue without its fee
        // (`contactNetworkFeeCredits`); a Platform one waits on the preflight,
        // which its own messages already cover.
        if route == .shieldedToCore, contactCoreFeeCredits > 0, contactNetworkFeeCredits == nil {
            return Self.feeEstimateUnavailableMessage
        }
        return nil
    }

    /// Why `requestedDuffs` cannot go on the Core → Core route, or nil when it
    /// fits. A contact payment is gated on confirmed coins while the From card
    /// shows them all, so right after a receive the shortfall can be just
    /// time — say so rather than "Insufficient balance". A typed address gates
    /// on the whole balance (no fee reserve), so it never needs this.
    private func coreToCoreShortfallMessage(requestedDuffs: UInt64) -> String? {
        let gate = coreToCoreGate
        if let reserveDuffs = gate.feeReserveDuffs,
           case .confirming(let duffs) = SwiftDashSDKWalletState.shared.sendVerdict(
               requestedDuffs: requestedDuffs,
               ceilingDuffs: gate.ceilingDuffs,
               reserveDuffs: reserveDuffs) {
            return SendAmountError.stillConfirming(duffs, ceilingDuffs: gate.ceilingDuffs).errorDescription
        }
        return TransferSpendAmountPolicy.insufficientBalanceMessage(
            balanceName: source.balanceName,
            requestedDuffs: requestedDuffs,
            spendableDuffs: gate.ceilingDuffs)
    }

    /// "You don't have that much" for the ACTIVE route, named after the balance
    /// it spends. Mirrors `canContinue`'s envelope route by route so a Continue
    /// button disabled on affordability is never left unexplained.
    private var insufficientBalanceMessage: String? {
        guard let route else { return nil }
        let balanceName = source.balanceName

        switch route {
        case .coreToCore:
            if let belowMinimum = CoreTxConstants.belowMinimumOutputMessage(duffs: dashDuffsUnsigned) {
                return belowMinimum
            }
            return coreToCoreShortfallMessage(requestedDuffs: dashDuffsUnsigned)

        case .coreToShielded:
            // The pool fee rides on top of the amount, so the spendable
            // envelope shrinks by the fee. Mirrors `canContinue`:
            // requested > spendable − fee ⟺ requested + fee > spendable.
            // The lock also pays its miner fee from the final pooled coins
            // (`canContinue` needs that fee quoted), so the envelope is
            // capped at the largest lock those coins fund; coins that cannot
            // be read leave the fee unknown. One read serves the ceiling and
            // the once-final check below.
            guard let feeDuffs = CoreToShieldedAmountPolicy.currentPoolFeeDuffs,
                  let coins = AssetLockFeeQuote.pooledCoins() else {
                return Self.feeEstimateUnavailableMessage
            }
            let state = SwiftDashSDKWalletState.shared
            let (spendableDuffs, reserveDuffs) = state.feeAwareMaxSendableAndReserve()
            let ceilingDuffs = Self.coreToShieldedCeilingDuffs(
                spendableDuffs: spendableDuffs, finalCoinValues: coins.finalValues, poolFeeDuffs: feeDuffs)
            // The asset lock spends only confirmed or InstantSend-locked coins,
            // so waiting is the fix when the balance fits once confirmed and
            // the coins then fund the lock, its miner fee included. It never
            // says nothing is usable: this ceiling does not bound what a drain
            // Max can lock.
            if case .confirming(let duffs) = state.sendVerdict(
                requestedDuffs: dashDuffsUnsigned,
                ceilingDuffs: ceilingDuffs,
                reserveDuffs: reserveDuffs &+ feeDuffs),
               let lockDuffs = coreToShieldedLockDuffs,
               coins.fundsOnceFinal(lockDuffs: lockDuffs) {
                return SendAmountError.fundsStillConfirming(duffs, nothingUsableYet: false).errorDescription
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: balanceName,
                requestedDuffs: dashDuffsUnsigned,
                spendableDuffs: ceilingDuffs)

        case .platformToPlatform:
            guard let reserve = feeReserveCredits else {
                return Self.feeEstimateUnavailableMessage
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: balanceName,
                requestedCredits: creditsPreview,
                balanceCredits: platformCredits,
                feeReserveCredits: reserve)

        case .platformToShielded:
            // Stay quiet while the preflight is still resolving: Continue is
            // disabled, but the amount is not yet known to be unaffordable.
            // A FAILED preflight is named — never an unexplained dead button.
            guard let capacity = platformShieldCapacity else {
                return shieldPreflightFailed
                    ? InternalTransferViewModel.platformShieldPreflightUnavailableMessage
                    : nil
            }
            guard capacity.canShield else {
                return InternalTransferViewModel.platformShieldHeadroomUnavailableMessage
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: balanceName,
                requestedCredits: creditsPreview,
                balanceCredits: capacity.maxShieldableCredits,
                feeReserveCredits: 0)

        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded:
            // The protocol refuses a withdrawal whose Core recipient would
            // receive less than the withdrawal minimum, Max included.
            if route == .shieldedToCore, creditsPreview < IdentityWithdrawViewModel.minimumWithdrawalCredits {
                return InternalTransferViewModel.coreWithdrawalMinimumMessage
            }
            // A Max sweep is planned against the real note set rather than the
            // amount+reserve envelope, so it is affordable by construction;
            // only Platform's withdrawal range bounds it.
            let feeKind = shieldedFeeKind(for: route)
            if isFullShieldedSweep {
                return ShieldedTransferCoordinator.withdrawalRangeError(
                    shieldedSweepAmountCredits ?? 0, feeKind: feeKind)?.errorDescription
            }
            // A withdrawal the balance holds but outside Platform's range says so first.
            if creditsPreview <= shieldedBalance,
               let outside = ShieldedTransferCoordinator.withdrawalRangeError(creditsPreview, feeKind: feeKind) {
                return outside.errorDescription
            }
            if exceedsContactShieldedMaximum, creditsPreview <= shieldedBalance {
                return ShieldedTransferCoordinator.contactShieldedMaximumMessage
            }
            // The ceiling is priced from the notes that would actually be
            // spent, so it supersedes the flat reserve — which always charges
            // a full-size bundle and would reject amounts a one- or two-note
            // spend can afford.
            if let fullCeiling = shieldedSpendCeilingCredits {
                let ceiling = fullCeiling > contactCoreFeeCredits ? fullCeiling - contactCoreFeeCredits : 0
                if creditsPreview > shieldedBalance {
                    // Simply more than the wallet holds: name that, rather than
                    // blaming note fragmentation.
                    return TransferSpendAmountPolicy.insufficientBalanceMessage(
                        balanceName: balanceName,
                        requestedDuffs: creditsPreview / 1000,
                        spendableDuffs: ceiling / 1000)
                }
                return creditsPreview > ceiling ? Self.shieldedSpendLimitMessage(ceiling, feeKind: feeKind) : nil
            }
            // No ceiling now (notes confirming, reconciling, unread or an
            // unpriced fee): fall back to the flat worst-case reserve, within
            // Platform's withdrawal range (above).
            guard let reserve = feeReserveCredits else {
                return Self.feeEstimateUnavailableMessage
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: balanceName,
                requestedCredits: creditsPreview,
                balanceCredits: shieldedBalance,
                feeReserveCredits: reserve + contactCoreFeeCredits)

        case .platformToCore:
            // The SDK's answer for this amount: quiet while it is still
            // being asked, the SDK's limits or reason when it refuses. When
            // the call itself failed, the balance envelope explains it where
            // the amount is above the balance; otherwise the failed attempt
            // is named, so a disabled Continue is never left unexplained.
            return PlatformWithdrawalAmountPolicy.validationMessage(
                requestedCredits: creditsPreview,
                state: withdrawalAmountState,
                localShortfallMessage: TransferSpendAmountPolicy.insufficientBalanceMessage(
                    balanceName: balanceName,
                    requestedCredits: creditsPreview,
                    balanceCredits: platformCredits,
                    feeReserveCredits: 0),
                unavailableMessage: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
        }
    }

    private static let feeEstimateUnavailableMessage = String(
        localized: "There was an error, please try again later",
        comment: "Send › Amount step: error when the network fee for the payment could not be estimated.")

    /// Gate for advancing from the address step to the amount step: the
    /// entered address decodes to a known destination and — on the balance-row
    /// send sheet — the pinned source can actually pay that destination type.
    /// The amount, balance, and sync checks live on the amount step
    /// (`canContinue`).
    var canAdvanceToAmount: Bool {
        destination != nil && !pinnedSourceMismatch
    }

    /// Affordability ceiling for the Core → Core route.
    ///
    /// A typed address rides the L1 payment processor, which rejects an
    /// unfundable send with its own error, so the raw balance is enough of a
    /// gate there. A contact payment charges the fee on top of the amount and
    /// is signed as soon as the amount step's Send is tapped, so it is held to
    /// the fee-aware envelope — the one Max already fills. The contact
    /// intro shows this figure too, so the balance on screen is one the Send
    /// button accepts.
    var coreToCoreSpendableDuffs: UInt64 { coreToCoreGate.ceilingDuffs }

    /// `coreToCoreSpendableDuffs` with the fee reserve it holds back — `nil`
    /// for the typed-address gate, which holds nothing back.
    private var coreToCoreGate: (ceilingDuffs: UInt64, feeReserveDuffs: UInt64?) {
        #if DASHPAY
        if contactRecipient != nil {
            let gate = SwiftDashSDKWalletState.shared.feeAwareMaxSendableAndReserve()
            return (gate.max, gate.reserve)
        }
        #endif
        return (coreBalanceDuffs, nil)
    }

    var canContinue: Bool {
        #if DASHPAY
        // Terminal for this contact for the rest of the session: see
        // `contactSendOutcomeIsUnknown`.
        if contactSendOutcomeIsUnknown { return false }
        #endif
        // An amount that cannot be represented in duffs is not spendable on
        // any route — checked before the routes, because the wrapped value the
        // conversion would otherwise produce is small enough to pass them.
        guard let duffs = dashDuffsIfRepresentable,
              !duffs.multipliedReportingOverflow(by: 1000).overflow
        else { return false }
        #if DASHPAY
        if isPreparingContactPayment || isSendingToContact || contactUnavailableMessage != nil { return false }
        #endif
        if isCoreShieldedDrain {
            // A whole-wallet spend is never authorized without an amount and
            // fee to show (an input-limit preview has neither), nor while a
            // previous operation is unresolved, nor against a stale context.
            return route == .coreToShielded && isChainSynced && !isBlockedBySync
                && !isCoreDrainLoading && !coreDrainMax.isPending
                && coreShieldedDrainConfirmation?.estimatedRecipientCredits != nil
                && coreShieldedDrainConfirmation?.totalFeeCredits != nil
                && (try? CoreShieldedDrainService.currentContext()) == coreShieldedDrainConfirmation?.context
        }
        if hasUnavailableSourceBalance { return false }
        guard dashDuffsUnsigned > 0, let route, !isBlockedBySync else { return false }
        if isBelowContactWithdrawalMinimum { return false }
        if contactCoreFeeCredits > 0, contactNetworkFeeCredits == nil { return false }
        switch route {
        case .coreToCore:
            return dashDuffsUnsigned >= CoreTxConstants.minOutputAmount
                && dashDuffsUnsigned <= coreToCoreSpendableDuffs
        case .coreToShielded:
            // Fee-on-top: the lock value is amount + pool fee, and the
            // asset-lock funding is an L1 spend — validate against the
            // fee-aware spendable envelope (same basis as Max), not the raw
            // balance. Fails closed when the estimate is unavailable, the
            // sum overflows or no miner fee can be quoted for the lock — same
            // policy as the internal transfer.
            guard let lockDuffs = coreToShieldedLockDuffs else { return false }
            return lockDuffs <= coreSpendableDuffs && coreToShieldedLockMinerFeeDuffs != nil
        case .platformToPlatform:
            guard let reserve = feeReserveCredits else { return false }
            return platformCredits >= reserve
                && creditsPreview <= platformCredits - reserve
        case .platformToShielded:
            // The SDK preflight is the sole affordability authority (the
            // aggregate Platform balance is not); nil capacity fails closed.
            return PlatformShieldAmountPolicy.canSubmit(
                requestedCredits: creditsPreview,
                capacity: platformShieldCapacity)
        case .platformToCore:
            // The SDK planned exactly this amount; anything else fails closed.
            return PlatformWithdrawalAmountPolicy.canSubmit(
                requestedCredits: creditsPreview, state: withdrawalAmountState)
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded:
            let feeKind = shieldedFeeKind(for: route)
            if isFullShieldedSweep {
                return shieldedSweepAmountCredits.map {
                    ShieldedTransferCoordinator.withdrawalRangeError($0, feeKind: feeKind) == nil
                } ?? false
            }
            guard ShieldedTransferCoordinator.withdrawalRangeError(creditsPreview, feeKind: feeKind) == nil else {
                return false
            }
            if exceedsContactShieldedMaximum { return false }
            if let ceiling = shieldedSpendCeilingCredits {
                return ceiling >= contactCoreFeeCredits && creditsPreview <= ceiling - contactCoreFeeCredits
            }
            guard let feeReserve = feeReserveCredits else { return false }
            let reserve = feeReserve + contactCoreFeeCredits
            return shieldedBalance >= reserve
                && creditsPreview <= shieldedBalance - reserve
        }
    }

    // MARK: - Max

    /// Source-aware Max fill — same envelopes as the internal transfer.
    func fillMaxFromWallet() {
        // The user's Max is their edit, like typing, even when it writes the
        // amount already there: it ends the hand-off.
        endSendHandOff()
        if hasUnavailableSourceBalance {
            clearShieldedMaxSelection()
            shieldedMaxNotice = String(localized: "Balance unavailable",
                comment: "Send › Amount step: notice after tapping Max while the balance of the selected source is not known yet. Max = send the whole balance.")
            return
        }
        // Platform → Core looks its maximum up first: with none known the tap
        // must leave the amount as it is, and clearing the selection would
        // already change it (an earlier Max keeps its exact duffs behind a
        // rounded fiat text).
        var platformWithdrawalMaximum: UInt64?
        if route == .platformToCore {
            guard let maximum = platformWithdrawalMaximumForMax() else { return }
            platformWithdrawalMaximum = maximum
        }
        // A sweep outside Platform's withdrawal range is no Max either: a typed amount stays, an earlier Max goes
        // with its amount (its text is no typed amount), and the notice says why.
        let sweep = shieldedSweepForMax()
        if let refusal = Self.sweepRangeRefusal(sweep) {
            if maxAmountDuffs != nil || isFullShieldedSweep {
                clearShieldedMaxSelection()
                isApplyingMax = true
                applyMaxAmountText(0)
                isApplyingMax = false
            }
            shieldedMaxNotice = refusal
            return
        }
        clearShieldedMaxSelection()
        let sourceDuffs: UInt64
        switch route {
        case .coreToCore, nil:
            // Fee-aware max: spendable minus the send fee reserve (mirrors
            // DSAccount.maxOutputAmount), never the raw total — which would
            // include unconfirmed/immature funds and leave no room for the fee.
            sourceDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
        case .coreToShielded:
            // Whole-wallet drain to the destination's Orchard address: the
            // SDK prices every eligible Core account with the fee on top and
            // no change, so the amount is its estimate, not a local
            // `spendable − fee`. The recipient is fixed at confirm.
            invoiceAmountDuffs = nil
            coreDrainMax.select()
            return
        case .platformToPlatform:
            sourceDuffs = creditsMinusFeeReserve(platformCredits) / 1000
        case .platformToShielded:
            // Max = the SDK preflight's executable capacity, floored to
            // whole duffs (never round a credit ceiling up to an amount the
            // transition cannot select).
            guard let capacity = platformShieldCapacity else {
                // Name a FAILED check instead of a perpetual "checking…",
                // and kick a fresh preflight either way — nothing else
                // retries until the route or balance changes. Compute the
                // notice first: the refresh clears `shieldPreflightFailed`.
                shieldedMaxNotice = shieldPreflightFailed
                    ? InternalTransferViewModel.platformShieldPreflightUnavailableMessage
                    : InternalTransferViewModel.platformShieldPreflightLoadingMessage
                refreshShieldPreflight()
                sourceDuffs = 0
                break
            }
            sourceDuffs = PlatformShieldAmountPolicy.maximumDuffs(capacity: capacity)
            if sourceDuffs == 0 {
                shieldedMaxNotice =
                    InternalTransferViewModel.platformShieldHeadroomUnavailableMessage
            }
        case .platformToCore:
            guard let platformWithdrawalMaximum else { return }
            sourceDuffs = platformWithdrawalMaximum
        case .shieldedToCore where paysContact:
            // A contact is paid an exact amount, never a sweep: the most one
            // transition can send, less the Core fee added on top.
            switch ShieldedTransferCoordinator.sweepAvailability(feeKind: .withdrawal) {
            case .ready(let plan):
                sourceDuffs = contactShieldedRecipientCredits(withinCeiling: plan.amountCredits) / 1000
            case .waitingForConfirmation(let credits):
                shieldedMaxNotice = Self.shieldedConfirmingMessage(credits)
                sourceDuffs = 0
            case .insufficientForFee:
                shieldedMaxNotice = InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
                sourceDuffs = 0
            case .unavailable:
                shieldedMaxNotice = String(
                    localized: "Your Shielded balance is not ready to spend. Sync and try Max again.",
                    comment: "Send › Amount step: notice after tapping Max when the private Shielded balance is not ready to spend. Max = send the whole balance.")
                sourceDuffs = 0
            }
        case .shieldedToCore, .shieldedToPlatform, .shieldedToShielded:
            // All three spend the pool, so all three plan Max against the real
            // note set. A flat reserve here would price a full-size bundle and
            // hand the unspent difference back as a change note.
            guard let sweep else { return }
            switch sweep.availability {
            case .ready(let plan):
                // A remainder the plan leaves behind gets no notice: the slot
                // under the amount carries errors only. A withdrawal's
                // recipient receives the plan less the Core fee.
                let recipientCredits = ShieldedTransferCoordinator.recipientCredits(
                    ofSpend: plan.amountCredits, feeKind: sweep.feeKind)
                if sweep.feeKind == .withdrawal,
                   recipientCredits < IdentityWithdrawViewModel.minimumWithdrawalCredits {
                    // The notes cover the pool fee but not the Core fee and
                    // the withdrawal minimum on top: say so rather than fill 0.
                    shieldedMaxNotice = InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
                    sourceDuffs = 0
                    break
                }
                isFullShieldedSweep = true
                shieldedSweepAmountCredits = recipientCredits
                sourceDuffs = recipientCredits / 1000
            case .waitingForConfirmation(let credits):
                shieldedMaxNotice = Self.shieldedConfirmingMessage(credits)
                sourceDuffs = 0
            case .insufficientForFee:
                shieldedMaxNotice = InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
                sourceDuffs = 0
            case .unavailable:
                shieldedMaxNotice = String(
                    localized: "Your Shielded balance is not ready to spend. Sync and try Max again.",
                    comment: "Send › Amount step: notice after tapping Max when the private Shielded balance is not ready to spend. Max = send the whole balance.")
                sourceDuffs = 0
            }
        }

        applyMax(duffs: sourceDuffs)
    }

    /// Max's amount, kept exact in duffs.
    func applyMax(duffs: UInt64) {
        invoiceAmountDuffs = nil
        isApplyingMax = true
        defer { isApplyingMax = false }
        applyMaxAmountText(duffs)
    }

    /// The pool's sweep on the current route, read once per Max tap: the
    /// range check and the amount it fills come from the same plan.
    private func shieldedSweepForMax() -> ShieldedSweepForMax? {
        guard let feeKind = shieldedFeeKind(for: route) else { return nil }
        return (feeKind, ShieldedTransferCoordinator.sweepAvailability(feeKind: feeKind))
    }

    /// Why the pool's sweep is no Max on the current route: a sweep is an
    /// exact spend of its notes, so one outside Platform's withdrawal range
    /// cannot be cut to it. nil when it is within it, or not ready.
    static func sweepRangeRefusal(_ sweep: ShieldedSweepForMax?) -> String? {
        guard let sweep, case .ready(let plan) = sweep.availability else { return nil }
        // In what the recipient receives: a withdrawal's sweep less the Core fee.
        let recipientCredits = ShieldedTransferCoordinator.recipientCredits(ofSpend: plan.amountCredits, feeKind: sweep.feeKind)
        return ShieldedTransferCoordinator.withdrawalRangeError(recipientCredits, feeKind: sweep.feeKind)?.errorDescription
    }

    /// The amount Max fills on Platform → Core: the latest maximum the SDK's
    /// amount planner reported. `nil` when none is known; the reason is then
    /// on screen, the question is asked again for the next tap, and the
    /// caller must leave the amount and the current Max selection untouched.
    private func platformWithdrawalMaximumForMax() -> UInt64? {
        // Read before the retry below, which clears the answer it is read
        // from.
        let knownMaximum = platformWithdrawableDuffs
        if PlatformWithdrawalAmountPolicy.shouldRecheckOnMax(state: withdrawalAmountState) {
            withdrawalAmountChecker.retry()
        }
        if knownMaximum == nil {
            let notice = PlatformWithdrawalAmountPolicy.maxUnavailableNotice(
                probe: withdrawalMaxProbe,
                noReasonMessage: InternalTransferViewModel.feeReserveExceedsBalanceMessage(source),
                unavailableMessage: InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
            shieldedMaxNotice = notice
            withdrawalMaxNotice = notice
            if preflightTask == nil {
                withdrawalMaxProbe = .idle
                refreshWithdrawalPreflight()
            }
        }
        return knownMaximum
    }

    /// Takes down or replaces the line Max left, but only if it is still the
    /// one on screen: an amount edit or another route's notice has otherwise
    /// already replaced it.
    private func updateWithdrawalMaxNotice(to notice: String?) {
        guard let shown = withdrawalMaxNotice else { return }
        withdrawalMaxNotice = nil
        guard shieldedMaxNotice == shown else { return }
        shieldedMaxNotice = notice
        withdrawalMaxNotice = notice
    }

    var isMaxSelected: Bool { maxAmountDuffs != nil }

    /// The Core drain's estimate, applied as the Max amount.
    func applyCoreDrainEstimate(_ duffs: UInt64?) {
        isApplyingMax = true
        defer { isApplyingMax = false }
        applyMaxAmountText(duffs ?? 0)
    }

    /// An exact amount as editor text in `unit`: the DASH amount itself, or
    /// its two-decimal fiat reading. nil without an exchange rate.
    static func exactAmountText(_ duffs: UInt64, in unit: InternalTransferUnit) -> String? {
        switch unit {
        case .dash:
            return editorText(duffs: duffs)
        case .fiat:
            guard let fiat = try? CurrencyExchanger.shared.convertDash(amount: duffs.dashAmount, to: App.fiatCurrency)
            else { return nil }
            return InternalTransferViewModel.formatTyped(fiat, fractionDigits: 2)
        }
    }

    private func applyMaxAmountText(_ duffs: UInt64) {
        // Max, the Core drain's estimate included, takes the amount over from
        // a scanned invoice: once it is cleared the editor's text is the amount.
        invoiceAmountDuffs = nil
        guard duffs > 0 else {
            maxAmountDuffs = nil
            amountText = "0"
            return
        }

        guard let text = Self.exactAmountText(duffs, in: unit) else {
            maxAmountDuffs = nil
            amountText = "0"
            return
        }
        maxAmountDuffs = duffs
        amountText = text
    }

    private func clearShieldedMaxSelection() {
        coreDrainMax.clear()
        maxAmountDuffs = nil
        isFullShieldedSweep = false
        shieldedSweepAmountCredits = nil
        shieldedMaxNotice = nil
    }

    static func shieldedConfirmingMessage(_ credits: UInt64) -> String {
        let formatted = (credits / 1000).formattedDashAmountWithoutCurrencySymbol
        return String(localized: "\(formatted) DASH is still confirming. Use Max again once it settles.",
            comment: "Send or Internal transfer › Amount: notice after Max while Shielded funds still confirm. %@ = Dash amount, no sign. Max = whole balance.")
    }

    /// Why an amount within the balance is above a ceiling: the fee above the
    /// balance for a ceiling below one duff, Platform's maximum withdrawal when that is
    /// the ceiling of `feeKind`; otherwise the notes.
    /// A nil `feeKind` here is a ceiling that is no Shielded spend's: only
    /// Identity to Core has one, the maximum withdrawal (unlike
    /// `withdrawalRangeError`, where nil is a spend with no range).
    static func shieldedSpendLimitMessage(
        _ ceiling: UInt64,
        feeKind: PlatformWalletManager.ShieldedFeeKind?
    ) -> String {
        // A ceiling below one duff carries no amount: the notes cannot pay their fee.
        if ceiling < PlatformPaymentIdentityFundingPolicy.creditsPerDuff {
            return InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
        }
        if feeKind.map({ ceiling == ShieldedTransferCoordinator.maximumSpendCredits(feeKind: $0) }) ?? true {
            return IdentityWithdrawViewModel.maximumWithdrawalMessage
        }
        return shieldedCeilingMessage(ceiling)
    }

    static func shieldedCeilingMessage(_ credits: UInt64) -> String {
        let formatted = (credits / 1000).formattedDashAmountWithoutCurrencySymbol
        return String(localized: "Your Shielded balance is split across notes, and at most \(formatted) DASH of it can be sent in one transaction. Send the rest afterwards.",
            comment: "Send › Amount: notice after Max when Shielded funds cannot all go in one transaction. %@ = Dash amount, no sign. Notes = balance pieces.")
    }

    // MARK: - Conversion on unit toggle

    private func convertAmountText(from old: InternalTransferUnit, to new: InternalTransferUnit) {
        let raw = rawTypedDecimal
        guard raw > 0 else { return }
        let currency = App.fiatCurrency
        do {
            switch (old, new) {
            case (.dash, .fiat):
                let fiat = try CurrencyExchanger.shared.convertDash(amount: raw, to: currency)
                amountText = InternalTransferViewModel.formatTyped(fiat, fractionDigits: 2)
            case (.fiat, .dash):
                let dash = try CurrencyExchanger.shared.convertToDash(amount: raw, currency: currency)
                amountText = InternalTransferViewModel.formatTyped(dash, fractionDigits: 8)
            default:
                break
            }
        } catch {
            // Rate fetch failed — leave `amountText` as-is so the user can re-type.
        }
    }
}


// MARK: - SyncingActivityMonitorObserver

extension SendViewModel: SyncingActivityMonitorObserver {
    nonisolated func syncingActivityMonitorProgressDidChange(_ progress: Double) {}

    nonisolated func syncingActivityMonitorStateDidChange(previousState: SyncingActivityMonitor.State,
                                                          state: SyncingActivityMonitor.State) {
        Task { @MainActor in
            self.isChainSynced = state == .syncDone
        }
    }
}
