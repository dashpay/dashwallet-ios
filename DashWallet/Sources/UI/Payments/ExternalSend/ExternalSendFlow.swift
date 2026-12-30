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

/// The coordinator behind every external-send entry point: which screen opens first, how the screens hand over
/// to one another and where each outcome leads. A host draws `step` and the ViewModels and acts on `onFinish` and
/// `onRequestFailed`. The flow is the one owner of its lifetime: a `Finish` ends it once, and a host forwards every
/// dismissal to `close()`.
@MainActor
final class ExternalSendFlow: ObservableObject {
    enum Step: Equatable {
        case address
        case send
        case selectSource
        case confirm
        case sendFailed(SendFailedContent)
        /// The money is held in an asset lock; `lockHeldViewModel` draws it.
        case lockHeld
        case sent(SendSuccessView)

        /// How this step touches the Send under it (`SendAmountViewModel.lockSource`); nil for Send itself and for
        /// Address, which closes Send.
        var sendTouch: SourceTouch? {
            switch self {
            case .address, .send: nil
            case .selectSource: .sourcePicker
            case .confirm, .sendFailed, .lockHeld, .sent: .sheetOnTop
            }
        }
    }

    /// How the flow ended. Each one is terminal: Address closes and the flow's open work is cancelled. Only a send
    /// closed while waiting (`onLateFinish`) and a held-lock Finish the holder left (`SendLockHeldViewModel`) report
    /// once after it.
    enum Finish: Equatable {
        case closed
        /// Back from Address to the Send menu it was opened from (SCR-01).
        case backToMenu
        /// The in-progress info Toast over Home.
        case toast(title: String, message: String)
        case success(SendSuccessView, txidWire: Data?, callbackURL: URL?)
        /// A send that failed after its host left the screen (`detach()`): no Send failed sheet to show it on.
        case failedAfterLeaving(SendFailedContent)
        /// The held-lock sheet ended without a Finish result (its Close, a swipe, the host dismissed, or a lock held
        /// once the host had left): the holder is told where to finish the lock, or, while Finish runs, that it is in
        /// progress, its result following once.
        case leftHeldLock(finishing: Bool)
        /// The payer's «Pay via Core» on a contact payment: nothing was sent or held, and the entry that opened Send
        /// opens its own Core payment to `contact` with `duffs` (nil after Max, so Core works out its own maximum, or
        /// when Send's field was empty).
        /// Raised only by `payViaCore(duffs:)`; the app never switches a payment to Core on its own.
        case payViaCore(ContactTarget, duffs: UInt64?)

        /// What the holder is told of a held lock left without a Finish result.
        @MainActor
        var heldLockNotice: Finish? {
            guard case .leftHeldLock(let finishing) = self else { return nil }
            return finishing
                ? .toast(title: SendOutcomeText.inProgressTitle, message: SendOutcomeText.inProgressMessage)
                : SendLockHeldViewModel.leftFinish
        }

        /// An outcome of the send itself, as opposed to the holder closing the flow.
        var isSendOutcome: Bool {
            switch self {
            case .toast, .success, .failedAfterLeaving, .leftHeldLock: true
            case .closed, .backToMenu, .payViaCore: false
            }
        }

        /// The case alone, for the log: never the text it carries.
        var logLabel: String {
            switch self {
            case .closed: "closed"
            case .backToMenu: "backToMenu"
            case .toast: "toast"
            case .success: "sent"
            case .failedAfterLeaving: "notSent"
            case .leftHeldLock: "leftHeldLock"
            case .payViaCore: "payViaCore"
            }
        }
    }

    /// A payment request that could not be fetched and has no address of its own to fall back to. Recoverable: the
    /// flow stays open on Address for a correction.
    struct RequestFailure: Equatable {
        let title: String
        let message: String
    }

    @Published private(set) var step: Step? {
        didSet {
            // A sheet over Send is a touch of Send: its source stays (MO-1239 AC-1).
            if let touch = step?.sendTouch { sendViewModel?.lockSource(touch) }
        }
    }
    @Published private(set) var addressViewModel: AddressViewModel?
    @Published private(set) var sendViewModel: SendAmountViewModel?
    @Published private(set) var confirmViewModel: ConfirmViewModel?
    @Published private(set) var selectSourceViewModel: SelectSourceViewModel?
    @Published private(set) var lockHeldViewModel: SendLockHeldViewModel?

    var onFinish: ((Finish) -> Void)?
    var onRequestFailed: ((RequestFailure) -> Void)?
    /// The outcome of a send closed while it waited on the network, with the wallet generation it was sent under:
    /// shown once the unlocked app of that wallet is on screen. Set by the host; it may outlive the flow.
    var onLateFinish: ((Finish, UInt64) -> Void)?

    private let network: WalletEnvironment.NetworkKind
    private let identityLookup: IdentityLooking
    private let recorder: PreparedSendRecorder
    private let balances: ExternalSendBalanceReading
    private let feeEstimator: SendFeeEstimating
    private let maxPlanner: SendMaxPlanning
    private let converter: SendAmountConverting
    private let currentIdentity: CurrentIdentityReading
    private let paymentRequests: PaymentRequestFetching
    private let clipboard: ClipboardReading
    private let initialRestoreSync: AnyPublisher<Bool, Never>
    private let initialRestoreSyncNow: () -> Bool
    private let lockResumer: HeldAssetLockResuming
    private let proverWarmUp: ShieldedProverWarmUp
    private let contactPlanChecks: ContactSourcePlanChecking
    private let contactSmallestFee: @MainActor () -> UInt64?
    private let sourceReadability: AnyPublisher<SourceReadability, Never>?
    private let router = SendOutcomeRouter()
    private var pinned: SendSource?
    /// A scan or link is being opened, from `open(_:)` until it reached a screen the holder can act on or the flow
    /// ended; another one meanwhile starts nothing.
    private(set) var isOpening = false
    /// The id of the last `open(_:)`: an open releases `isOpening` only while it is still the last one.
    private var openID = 0
    /// A `Finish` was reported: nothing opens or reports after it.
    private var isEnded = false
    /// The host left the screen while the send ran (`detach()`): the outcome is still reported, as a `Finish`.
    private var isDetached = false
    /// A Retry is fetching the payment request again; another Retry meanwhile starts nothing.
    @Published private(set) var isRefetchingRequest = false
    /// Whether Retry fetches the payment request of the send that failed anew (`failedRequestNeedsRefetch(_:request:)`).
    private var failedRequestNeedsRefetch = false

    /// A payment request is built again as it is only after a refusal that passes by itself (offline, another send in
    /// the one send slot) gave its single-use claim back; fetching it then would only fail the same way. Any other
    /// failure fetches it anew: its claim is held (a broadcast was tried), or the request itself was refused (expired,
    /// verified on another network), which only a new request can change.
    static func failedRequestNeedsRefetch(_ outcome: SendOutcome, request: SendAmountRequest) -> Bool {
        if request.destination.verifiedRequest?.confirmation.sendGuard.isClaimed == true { return true }
        switch outcome {
        case .notSent(.offline), .notSent(.earlierPaymentPending):
            return false
        case .sent, .inFlight, .lockHeld, .notSent:
            return true
        }
    }
    /// Why Retry's fetch of the payment request failed, shown on the Send-failed sheet that is on screen then; a new
    /// Retry clears it.
    @Published private(set) var retryFailure: RequestFailure?
    /// The Retry's fetch, cancelled when the flow closes so a closed flow does not open Send.
    private var refetchTask: Task<Void, Never>?
    /// The open of a scanned, linked or resolved destination (its Identity check or its payment-request fetch),
    /// cancelled when another one starts or the flow ends so it does not open Send on a flow that is gone.
    private var openTask: Task<Void, Never>?
    private var destination: Destination?
    private var recipient: IdentityRecipient?
    /// The Confirm whose send is being prepared while Send is on screen. Leaving Send or another Continue abandons it.
    private var preparing: ConfirmViewModel?

    init(
        network: WalletEnvironment.NetworkKind = WalletEnvironment.networkKind,
        identityLookup: IdentityLooking = IdentityLookupService(
            platform: SwiftDashSDKIdentityPlatformReader(), currentIdentity: WalletCurrentIdentityProvider()),
        executor: ExternalSendExecuting? = nil,
        balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
        feeEstimator: SendFeeEstimating = ExternalSendFeeEstimator(),
        maxPlanner: SendMaxPlanning = LiveSendMaxPlanner(),
        converter: SendAmountConverting = LiveSendAmountConverter(),
        currentIdentity: CurrentIdentityReading = WalletCurrentIdentityReader(),
        paymentRequests: PaymentRequestFetching? = nil,
        clipboard: ClipboardReading = LiveClipboard(),
        initialRestoreSync: AnyPublisher<Bool, Never> = WalletSendService.coreSpendBlockedByInitialRestoreSync,
        initialRestoreSyncNow: @escaping () -> Bool = { WalletSendService.isCoreSpendBlockedByInitialRestoreSync },
        lockResumer: HeldAssetLockResuming? = nil,
        proverWarmUp: ShieldedProverWarmUp? = nil,
        contactPlanChecks: ContactSourcePlanChecking = LiveContactSourcePlanChecks(),
        contactSmallestFee: @escaping @MainActor () -> UInt64? = { IdentityShieldedTransferPlanner.liveSmallestFee() },
        sourceReadability: AnyPublisher<SourceReadability, Never>? = nil
    ) {
        self.network = network
        self.identityLookup = identityLookup
        recorder = PreparedSendRecorder(executor ?? ExternalSendExecutor())
        self.balances = balances
        self.feeEstimator = feeEstimator
        self.maxPlanner = maxPlanner
        self.converter = converter
        self.currentIdentity = currentIdentity
        self.paymentRequests = paymentRequests ?? LivePaymentRequestFetcher()
        self.clipboard = clipboard
        self.initialRestoreSync = initialRestoreSync
        self.initialRestoreSyncNow = initialRestoreSyncNow
        self.lockResumer = lockResumer ?? LiveHeldAssetLockResumer()
        self.proverWarmUp = proverWarmUp ?? .shared
        self.contactPlanChecks = contactPlanChecks
        self.contactSmallestFee = contactSmallestFee
        self.sourceReadability = sourceReadability
    }

    // MARK: - Entry points

    /// Opens the Address screen, and starts building the Shielded prover's key when Shielded holds money.
    func start() {
        guard !isEnded else { return }
        let address = AddressViewModel(network: network, identityLookup: identityLookup, pasteboard: clipboard)
        address.onResolved = { [weak self] destination, recipient in self?.resolved(destination, recipient) }
        addressViewModel = address
        step = .address
        proverWarmUp.startIfNeeded()
    }

    /// Opens the Address screen with a balance pinned as the source.
    func start(pinned source: SendSource) {
        pinned = source
        start()
    }

    /// Opens Send for a destination that is already known. An Identity ID is checked on Address first.
    func start(destination: Destination, recipient: IdentityRecipient? = nil,
               prefetched: PaymentRequestDetails? = nil) async {
        guard !isEnded else { return }
        if addressViewModel == nil { start() }
        // Tracked like a typed entry, so ending the flow cancels the check or the fetch and a late answer opens
        // nothing.
        openTask?.cancel()
        let task = Task<Void, Never> {
            if destination.type == .identityID, recipient == nil {
                await addressViewModel?.handleScanned(destination)
            } else {
                // Address shows what opened Send, so Back returns to it.
                addressViewModel?.show(destination)
                await open(destination, recipient, prefetched: prefetched)
            }
        }
        openTask = task
        await task.value
    }

    /// The one entry for the Send menu's scanner, the address field's scanner and dash: links, with the scan or link
    /// read once into `input`. Address shows at once and `isOpening` holds from this call until the input reached a
    /// screen the holder can act on, a request failed, or the flow ended; an earlier open that ends later does not
    /// release it. A request the scanner already fetched is used instead of a second fetch. Returns the task opening
    /// it; nil when another scan is being opened or the flow ended, and nothing starts.
    @discardableResult
    func open(_ input: ScanInput) -> Task<Void, Never>? {
        guard !isOpening, !isEnded else { return nil }
        if addressViewModel == nil { start() }
        isOpening = true
        openID += 1
        let id = openID
        return Task {
            await start(destination: input.destination, prefetched: input.prefetched)
            if id == openID { isOpening = false }
        }
    }

    // MARK: - Navigation

    func backFromAddress() {
        finish(.backToMenu)
    }

    func backFromSend() {
        guard !isEnded else { return }
        // A running send keeps Send and its Confirm: its outcome is still to show.
        guard confirmViewModel?.state != .sending else {
            DWLogger.log("External send: Back refused while a send runs")
            // A navigation pop that already happened reads the step again and comes back to Confirm, on the next
            // turn of the main loop: a change sent inside the pop's own update can be folded into it.
            DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() }
            return
        }
        // A contact's Send was opened from the contact, with no Address step: Back leaves the flow (SCR-04).
        if case .dashPayContact = destination?.type {
            finish(.backToMenu)
            return
        }
        abandonPreparation()
        // A Confirm still shown reports nothing back once the flow left Send.
        if let confirm = confirmViewModel { abandon(confirm) }
        sendViewModel?.close()
        sendViewModel = nil
        confirmViewModel = nil
        step = .address
        // Address shows again what it handed on: Continue goes on with a field that is not empty, unedited.
        addressViewModel?.reopen()
    }

    /// The From row's tap: a touch of Send as it lands, before the picker's own Task runs (MO-1239 AC-1).
    func selectSourceTapped() {
        sendViewModel?.lockSource(.sourcePicker)
        Task { await showSelectSource() }
    }

    func showSelectSource() async {
        guard !isEnded, let sendViewModel, let destination else { return }
        abandonPreparation()
        let select = SelectSourceViewModel(
            destination: destination, selected: sendViewModel.source, currentIdentity: currentIdentity)
        select.onPick = { [weak self] source, facts in
            guard let self, !isEnded else { return }
            step = .send
            Task { await sendViewModel.pickSource(source, facts: facts) }
        }
        // Shown at once in its loading state; this is the one load.
        selectSourceViewModel = select
        step = .selectSource
        await select.load()
    }

    func closeSelectSource() {
        guard !isEnded else { return }
        step = .send
    }

    /// Back to Send for another attempt; a contact payment reads its source again. A payment request that cannot be
    /// built again (`failedRequestNeedsRefetch`) is fetched again first; one a refusal gave back goes to Send as it is.
    func retryFromSendFailed() {
        guard !isEnded else { return }
        confirmViewModel = nil
        if case .dashPayContact = destination?.type {
            // A contact payment is reviewed again on the balance as it is now: a Max is worked out again from the next
            // plan, never kept as a number (SCR-04 «returned», AC-06).
            step = .send
            if let sendViewModel { Task { await sendViewModel.confirmReportedPlanChanged() } }
            return
        }
        guard let destination, destination.verifiedRequest != nil, let url = destination.paymentRequestURL,
              failedRequestNeedsRefetch else {
            step = .send
            return
        }
        guard !isRefetchingRequest else { return }
        retryFailure = nil
        isRefetchingRequest = true
        refetchTask = Task {
            await refetchRequest(url: url, callbackScheme: destination.callbackScheme,
                                 isCallbackRequired: destination.isCallbackRequired)
        }
    }

    /// Leaves the held lock for the transaction details' Rebroadcast. Allowed while Finish runs, because the resume can
    /// wait for the lock's proof without a deadline: the resume is not cancelled and goes on.
    /// The sheet's Close and its swipe; SwiftUI also writes the sheet closed when a link, a scan or a switch dismisses
    /// the host. Every one ends as `leftHeldLock` (`finish`); a running Finish goes on and reports its result itself.
    func closeFromLockHeld() {
        if lockHeldViewModel?.isFinishing == true {
            DWLogger.log("External send: left the held-lock sheet while Finish runs")
        }
        finish(.closed)
    }

    /// The payer's «Pay via Core»: ends a contact payment, dropping what was prepared, so the entry can open its Core
    /// payment. A payment that is not to a contact has no Core payment to carry to and ends nothing.
    func payViaCore(duffs: UInt64?) {
        guard case .dashPayContact(let contact) = destination?.type else { return }
        finish(.payViaCore(contact, duffs: duffs))
    }

    func closeFromSendFailed() {
        finish(.closed)
    }

    /// The holder's Close, and every dismissal of the host but one while a send runs (`detach()`). A flow that
    /// already ended reports nothing. Returns how it ended (nil when it had ended already): a host that left the
    /// screen reads the held lock's notice from it, as it no longer handles a finish.
    @discardableResult
    func close() -> Finish? {
        finish(.closed)
    }

    /// Confirm's send is running: the money may already be moving, so the flow must not end before its outcome.
    var isSending: Bool { !isEnded && confirmViewModel?.isSendRunning == true }

    /// A send is running in some flow, until its executor returned, also after Close on a slow network: paying the
    /// same request again before its outcome is known is refused, at a new scan or link and at every Continue.
    static var isAnySendRunning: Bool { PreparedSendRecorder.runningSends > 0 }

    /// The wallet generation the running or last send was prepared under (`ExternalSendContext`); nil before a send.
    var sendWalletGeneration: UInt64? { recorder.lastSent?.context?.generation }

    /// The host left the screen while the send ran (a link, a scan or DashConnect dismissed it): the send goes on and
    /// its outcome is still reported, a failure included, which would otherwise wait on a Send failed sheet that is
    /// gone. Nothing else opens: the open and a Retry's fetch are cancelled.
    func detach() {
        guard isSending else { return }
        isDetached = true
        isOpening = false
        openTask?.cancel()
        cancelRefetch()
    }

    // MARK: - Internals

    private func resolved(_ destination: Destination, _ recipient: IdentityRecipient?) {
        guard !isEnded else { return }
        if Self.needsFetch(destination) {
            openTask?.cancel()
            openTask = Task { await open(destination, recipient) }
        } else {
            openSend(destination, recipient)
        }
    }

    private static func needsFetch(_ destination: Destination) -> Bool {
        destination.type == .paymentRequest || destination.paymentRequestURL != nil
    }

    private func open(_ destination: Destination, _ recipient: IdentityRecipient?,
                      prefetched: PaymentRequestDetails? = nil) async {
        guard Self.needsFetch(destination), let url = destination.paymentRequestURL else {
            openSend(destination, recipient)
            return
        }
        let check = addressViewModel?.beginChecking()
        defer { if let check { addressViewModel?.endChecking(check) } }
        do {
            let fetched = try await requestDestination(
                url: url, callbackScheme: destination.callbackScheme,
                isCallbackRequired: destination.isCallbackRequired, prefetched: prefetched)
            guard !Task.isCancelled else { return }
            openSend(fetched, nil)
        } catch {
            guard !Task.isCancelled else { return }
            // A required request (`req-r`) is never replaced by the link's own address.
            guard destination.type == .coreAddress, !destination.isPaymentRequestRequired else {
                finishRequestFailed(error)
                return
            }
            // An optional request URL is dropped and the link's own address is paid, as the current Send does.
            openSend(destination.droppingPaymentRequest(), nil)
        }
    }

    /// Fetches and verifies the payment request at `url`, or takes `prefetched`, and returns the destination that pays
    /// it.
    private func requestDestination(
        url: URL, callbackScheme: String?, isCallbackRequired: Bool = false, prefetched: PaymentRequestDetails? = nil
    ) async throws -> Destination {
        let details: PaymentRequestDetails
        if let prefetched {
            details = prefetched
        } else {
            details = try await paymentRequests.fetch(url: url, callbackScheme: callbackScheme)
        }
        return Destination(
            type: .coreAddress, text: details.address, amountDuffs: details.amountDuffs,
            label: details.merchantName, message: details.memo, paymentRequestURL: url,
            callbackScheme: callbackScheme, isCallbackRequired: isCallbackRequired, isVerifiedMerchant: details.isSecure,
            verifiedRequest: details.confirmation)
    }

    /// Opens Send for the payment request fetched again, from the source the failed attempt used. A fetch the flow
    /// cancelled opens nothing and reports nothing.
    private func refetchRequest(url: URL, callbackScheme: String?, isCallbackRequired: Bool) async {
        let source = sendViewModel?.source
        do {
            let fetched = try await requestDestination(
                url: url, callbackScheme: callbackScheme, isCallbackRequired: isCallbackRequired)
            guard !Task.isCancelled else { return }
            endRefetch()
            openSend(fetched, nil, pinnedSource: source)
        } catch {
            guard !Task.isCancelled else { return }
            DWLogger.log("External send: Retry could not fetch the payment request (\(type(of: error)))")
            endRefetch()
            retryFailure = Self.requestFailure(error)
        }
    }

    private func endRefetch() {
        refetchTask = nil
        isRefetchingRequest = false
    }

    private func cancelRefetch() {
        refetchTask?.cancel()
        endRefetch()
    }

    /// Recoverable: the flow stays open on Address, so the open is over but nothing is closed.
    private func finishRequestFailed(_ error: Error) {
        DWLogger.log("External send: the payment request could not be fetched (\(type(of: error)))")
        isOpening = false
        // The holder stays on Address with what it handed on: Continue goes on with a field that is not empty
        // again, unedited.
        addressViewModel?.reopen()
        onRequestFailed?(Self.requestFailure(error))
    }

    private static func requestFailure(_ error: Error) -> RequestFailure {
        RequestFailure(title: String(localized: "Couldn't make payment", comment: "Send › Address step: title of the error shown when the payment request behind a link or scan could not be fetched."),
                       message: error.localizedDescription)
    }

    private func openSend(_ destination: Destination, _ recipient: IdentityRecipient?,
                          pinnedSource: SendSource? = nil) {
        guard !isEnded else { return }
        // A Shielded address is paid with a proof from every source: the key is built ahead of it.
        if destination.type == .shieldedAddress { proverWarmUp.startIfNeeded(paysShielded: true) }
        abandonPreparation()
        self.destination = destination
        self.recipient = recipient
        let send = SendAmountViewModel(
            destination: destination, pinnedSource: pinnedSource ?? pinned, recipient: recipient, balances: balances,
            feeEstimator: feeEstimator, maxPlanner: maxPlanner, converter: converter, currentIdentity: currentIdentity,
            initialRestoreSync: initialRestoreSync, initialRestoreSyncNow: initialRestoreSyncNow,
            contactSmallestFee: contactSmallestFee, contactPlanChecks: contactPlanChecks,
            sourceReadability: sourceReadability)
        send.onContinue = { [weak self] request in await self?.openConfirm(request) }
        // A Send this one replaces (a Retry's request fetched again) stops its reads and plans.
        sendViewModel?.close()
        send.onPayViaCore = { [weak self] in self?.payViaCore(duffs: $0) }
        sendViewModel = send
        step = .send
    }

    /// Prepares the send while Send stays on screen, and opens Confirm only once that is over; the PIN prompt comes
    /// later, on Confirm's Send (ADR-0093). Any prepare that did not succeed keeps the holder on Send: a fee that could
    /// not be read shows there with Send's Try again. Only the latest preparation can open Confirm: one the flow has
    /// left is cancelled, which discards its send.
    private func openConfirm(_ request: SendAmountRequest) async {
        guard !isEnded, let sendViewModel else { return }
        // Whatever opened this flow (the menu, a paste, a scan): no second send while one runs.
        guard !Self.isAnySendRunning else {
            DWLogger.log("External send: Continue refused, a send is still running")
            onRequestFailed?(RequestFailure(
                title: SendOutcomeText.anotherRunningTitle, message: SendOutcomeText.notStartedMessage))
            return
        }
        let confirm = ConfirmViewModel(
            request: request, recipient: recipient, executor: recorder, balances: balances, converter: converter)
        confirm.onBackToSend = { [weak self] reason in
            guard let self, !isEnded else { return }
            // A detached flow has no Send to go back to, and its host holds it until it finishes: a return from a
            // running send ends it, with what the return means, as every other outcome of a detached flow ends it.
            if isDetached { return endDetached(returningToSend: reason, request: request) }
            confirmViewModel = nil
            step = .send
            Self.report(reason, to: sendViewModel)
        }
        confirm.onOutcome = { [weak self, weak confirm] outcome in
            self?.route(outcome, request: request, sentDetails: confirm?.sentDetails(at: Date()))
        }
        // Captured, not read through the flow: a send closed while waiting can end after the flow is gone.
        confirm.onLateOutcome = { [router, recorder, onLateFinish] outcome in
            Self.reportLate(outcome, request: request, router: router, recorder: recorder, report: onLateFinish)
        }
        abandonPreparation()
        preparing = confirm
        await confirm.start()
        let isCurrent = preparing === confirm && step == .send && self.sendViewModel === sendViewModel
        if preparing === confirm { preparing = nil }
        guard isCurrent else { return abandon(confirm) }
        guard confirm.state == .ready else { return }
        confirmViewModel = confirm
        step = .confirm
    }

    /// A return to Send that reaches a detached flow ends it: a check the payer did not give on Confirm's Send (or a
    /// cancel) sent nothing by their own choice and closes it with nothing to show (AC-11); anything else returned
    /// with nothing sent is a send that failed after the host left.
    private func endDetached(returningToSend reason: ConfirmViewModel.BackToSend, request: SendAmountRequest) {
        DWLogger.log("External send: a detached flow's return to Send (\(reason)) ends it")
        switch reason {
        case .cancelled:
            finish(.closed)
        case .planChanged, .sourceHeld, .balanceNotEnough, .feeFailed, .initialRestoreSync, .amountRefused,
             .contactRefused, .fundsStillConfirming, .identityUnverified:
            route(.notSent(.failed), request: request, sentDetails: nil)
        }
    }

    /// Tells Send why Confirm closed back onto it.
    private static func report(_ reason: ConfirmViewModel.BackToSend, to sendViewModel: SendAmountViewModel) {
        switch reason {
        case .balanceNotEnough: Task { await sendViewModel.confirmReportedNotEnough() }
        case .amountRefused(let refusal): Task { await sendViewModel.confirmReportedAmountRefused(refusal) }
        case let .fundsStillConfirming(confirming, nothingUsableYet):
            Task { await sendViewModel.confirmReportedStillConfirming(confirming, nothingUsableYet: nothingUsableYet) }
        case .feeFailed: sendViewModel.confirmReportedFeeFailure()
        case .initialRestoreSync: sendViewModel.confirmReportedRestoreSync()
        case .identityUnverified: sendViewModel.confirmReportedIdentityUnverified()
        case .contactRefused(let refusal): sendViewModel.confirmReportedContactRefusal(refusal)
        case .planChanged: Task { await sendViewModel.confirmReportedPlanChanged() }
        case .sourceHeld: Task { await sendViewModel.confirmReportedSourceHeld() }
        case .cancelled: break
        }
    }

    private func abandonPreparation() {
        guard let confirm = preparing else { return }
        preparing = nil
        abandon(confirm)
    }

    /// Cancels a Confirm the flow has left without letting it report back: its send is discarded, at once when it is
    /// prepared or as soon as the preparation returns, and a preparation that fails shows nothing.
    private func abandon(_ confirm: ConfirmViewModel) {
        confirm.onBackToSend = nil
        confirm.onOutcome = nil
        confirm.close()
    }

    /// An outcome that arrives after the flow ended (the host was dismissed while the send ran) moves no step.
    /// `sentDetails`: the send as its Confirm showed it, taken when the outcome arrived.
    private func route(_ outcome: SendOutcome, request: SendAmountRequest, sentDetails: SendSuccessDetails?) {
        guard !isEnded else { return }
        confirmViewModel = nil
        let txidWire = recorder.lastSent?.txidWire
        switch router.destination(
            for: outcome, request: request, hasTransaction: txidWire != nil, sentDetails: sentDetails) {
        case .success(let view):
            Self.logSuccess(view, route: request.route)
            step = .sent(view)
            finish(.success(view, txidWire: txidWire, callbackURL: recorder.lastSent?.callbackURL))
        case let .infoToast(title, message):
            finish(.toast(title: title, message: message))
        case .sendFailed(let content):
            if isDetached {
                finish(.failedAfterLeaving(content))
                return
            }
            failedRequestNeedsRefetch = Self.failedRequestNeedsRefetch(outcome, request: request)
            step = .sendFailed(content)
            // A Max not confirmed at send: Send plans it again behind Send failed, so Retry opens it planned on the
            // balance as it is now, or with the SDK's reason and Try again.
            if case .notSent(.balanceChanged) = outcome, let sendViewModel {
                Task { await sendViewModel.confirmReportedNotEnough() }
            }
            // A Core top-up whose identity's owner no longer verified after the PIN: Retry lands on Send's identity
            // line, whose Try again reads the Current identity again.
            if case .notSent(.identityUnverified) = outcome, let sendViewModel {
                sendViewModel.confirmReportedIdentityUnverified()
            }
        case .lockHeld(let lock):
            // The host left while the send ran: the holder finishes the lock from its transaction details.
            if isDetached {
                finish(.leftHeldLock(finishing: false))
                return
            }
            let viewModel = SendLockHeldViewModel(lock: lock, resumer: lockResumer)
            viewModel.onFinished = { [weak self] result in
                self?.finishedLockHeld(result, route: request.route, sentDetails: sentDetails)
            }
            // Captured by value: the flow and its host may be gone when a Finish the holder left ends.
            let late = onLateFinish
            let generation = sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration
            viewModel.onLateResult = { late?($0, generation) }
            lockHeldViewModel = viewModel
            step = .lockHeld
        }
    }

    /// A Finish's result while the sheet is up; one the holder left goes to `onLateResult` instead.
    private func finishedLockHeld(
        _ result: SendLockHeldViewModel.Result, route: SendRoute, sentDetails: SendSuccessDetails?
    ) {
        guard !isEnded else { return }
        switch result {
        case .completed:
            // The held lock finished the send: it has no Core transaction screen either.
            let view = sentDetails.map { SendSuccessView.sendDetails($0.sent(at: Date())) } ?? .sentToast
            Self.logSuccess(view, route: route)
            step = .sent(view)
            finish(.success(view, txidWire: nil, callbackURL: nil))
        case .info(let message):
            finish(.toast(title: "", message: message))
        }
    }

    /// How a send the holder closed while it waited on the network ended, reported once: the holder was told it is in
    /// progress, so a definite outcome (sent, or nothing sent) is theirs to see. Still in flight says nothing new.
    /// Its success is shown after leaving as the Sent Toast, so it carries no details to draw.
    private static func reportLate(_ outcome: SendOutcome, request: SendAmountRequest, router: SendOutcomeRouter,
                                   recorder: PreparedSendRecorder, report: ((Finish, UInt64) -> Void)?) {
        let finish: Finish
        let txidWire = recorder.lastSent?.txidWire
        switch router.destination(for: outcome, request: request, hasTransaction: txidWire != nil) {
        case .success(let shown):
            finish = .success(shown, txidWire: txidWire, callbackURL: recorder.lastSent?.callbackURL)
        case .sendFailed(let content):
            finish = .failedAfterLeaving(content)
        case .lockHeld:
            finish = .leftHeldLock(finishing: false)
        case .infoToast:
            DWLogger.log("External send: a send closed while waiting is still in flight")
            return
        }
        report?(finish, recorder.lastSent?.context?.generation ?? SwiftDashSDKWalletRuntime.activeWalletGeneration)
    }

    private static func logSuccess(_ view: SendSuccessView, route: SendRoute) {
        let shown: String
        switch view {
        case .transactionDetails: shown = "transaction details"
        case .sendDetails: shown = "send details"
        case .toast: shown = "toast"
        }
        DWLogger.log("External send success screen route=\(route) view=\(shown)")
    }

    /// Ends the flow once: releases the opening, cancels the open, the Retry's fetch and a preparation still running,
    /// discards a Confirm that is not sending, closes Address and reports `result`. Later calls do nothing.
    @discardableResult
    private func finish(_ requested: Finish) -> Finish? {
        guard !isEnded else { return nil }
        var result = requested
        // The one exit of the held-lock sheet: its Close, a swipe, SwiftUI writing it closed as the host is dismissed,
        // and `close()` all end here, and the holder is told about the lock.
        if case .closed = requested, step == .lockHeld, let lockHeldViewModel {
            result = .leftHeldLock(finishing: lockHeldViewModel.leave())
        }
        isEnded = true
        isOpening = false
        openTask?.cancel()
        cancelRefetch()
        abandonPreparation()
        // A Confirm left by a dismissal discards its send, also while Send's checks run (they end abandoned); a running
        // send is never discarded (the host detaches the flow first, so its outcome is still reported).
        if let confirm = confirmViewModel, !confirm.isSendRunning { abandon(confirm) }
        // Its reads and plans (the Max planned again behind Send failed, a source pick) end with it.
        sendViewModel?.close()
        addressViewModel?.close()
        onFinish?(result)
        return result
    }
}

/// The executor the Confirm sheet uses, keeping the send it last ran so the flow can read its transaction id and the
/// merchant's callback URL once the send is over. A preparation that finishes later never takes its place.
@MainActor
private final class PreparedSendRecorder: ExternalSendExecuting {
    private let base: ExternalSendExecuting
    private(set) var lastSent: PreparedExternalSend?

    init(_ base: ExternalSendExecuting) {
        self.base = base
    }

    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> PreparedExternalSend {
        try await base.prepare(
            route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits,
            destinationOwner: destinationOwner)
    }

    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization {
        await base.authorize(prepared, promptOpens: promptOpens)
    }

    /// Sends running now in any flow, counted until the executor returns.
    private(set) static var runningSends = 0

    func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
        lastSent = prepared
        Self.runningSends += 1
        defer { Self.runningSends -= 1 }
        return await base.send(prepared)
    }

    func discard(_ prepared: PreparedExternalSend) {
        base.discard(prepared)
    }
}
