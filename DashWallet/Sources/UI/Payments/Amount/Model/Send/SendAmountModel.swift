//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

// MARK: - SendAmountError

enum SendAmountError: Error, Equatable, ColorizedText, LocalizedError {
    case insufficientFunds
    case syncingChain
    case networkUnavailable
    /// "Max" had nothing to fill in, carrying the reason (empty balance,
    /// funds still confirming, or a balance below the fee reserve). Built by
    /// `InternalTransferViewModel.coreZeroMaxMessage`.
    case maxUnavailable(String)
    /// The amount is more than the confirmed balance but would fit once the
    /// carried amount (duffs) confirms. It names no usable amount: the
    /// builder's selection skips inputs another payment has reserved, which
    /// the app cannot see. `nothingUsableYet` is set only when the gate
    /// certainly accepts nothing. See `SwiftDashSDKWalletState.sendVerdict`.
    case fundsStillConfirming(UInt64, nothingUsableYet: Bool)

    var errorDescription: String? {
        switch self {
        case .maxUnavailable(let message): return message
        case .fundsStillConfirming(let duffs, let nothingUsableYet):
            if nothingUsableYet {
                return String(localized: "Nothing can be sent yet — \(duffs.formattedDashAmountWithoutCurrencySymbol) DASH is still confirming. Wait a few minutes.",
                              comment: "Send › Amount step: error when the whole balance is still confirming. %@ = a Dash amount without its sign (e.g. 0.25).")
            }
            return String(localized: "\(duffs.formattedDashAmountWithoutCurrencySymbol) DASH is still confirming.",
                          comment: "Send › Amount step: error when the amount fits only once incoming funds confirm. %@ = a Dash amount without its sign (e.g. 0.25).")
        case .insufficientFunds: return String(localized: "Insufficient funds", comment: "Send › Amount step: error when the balance is too small for the entered amount.")
        case .syncingChain: return String(localized: "Wait until wallet is synced to complete the transaction",
                                                     comment: "Send › Amount step: error when the wallet is still syncing with the blockchain.")
        case .networkUnavailable: return String(localized: "Network Unavailable",
                                                         comment: "Error state title when the device has no internet connection (Send, Buy & Sell, Coinbase, DashPay).")
        }
    }

    var textColor: UIColor {
        switch self {
        case .insufficientFunds: return .systemRed
        case .syncingChain: return .secondaryLabel
        case .networkUnavailable: return .secondaryLabel
        // Informational, not a failure the user caused — same weight as the
        // syncing notice rather than the red insufficient-funds text.
        case .maxUnavailable: return .secondaryLabel
        // The money is there; it only needs time.
        case .fundsStillConfirming: return .secondaryLabel
        }
    }
}

extension SendAmountError {
    /// The refusal a wallet gate's verdict names, or `nil` when the amount
    /// fits: "still confirming" when the coins the gate does not count yet
    /// would cover it, else "Insufficient funds". `ceilingDuffs` is the most
    /// an ordinary Core send's gate accepts; nil gives no ceiling, so a
    /// confirming refusal never says nothing is usable.
    init?(refusing verdict: SendFundsVerdict, ceilingDuffs: UInt64?) {
        switch verdict {
        case .fits: return nil
        case .confirming(let duffs):
            self = ceilingDuffs.map { .stillConfirming(duffs, ceilingDuffs: $0) }
                ?? .fundsStillConfirming(duffs, nothingUsableYet: false)
        case .insufficient: self = .insufficientFunds
        }
    }

    /// "Still confirming" for an ordinary Core send whose gate accepts at most
    /// `ceilingDuffs`. A ceiling below the smallest output a send may pay
    /// leaves nothing this gate accepts. The inputs behind any other ceiling
    /// may be reserved by another payment, so it names no amount.
    static func stillConfirming(_ duffs: UInt64, ceilingDuffs: UInt64) -> SendAmountError {
        .fundsStillConfirming(duffs, nothingUsableYet: ceilingDuffs < CoreTxConstants.minOutputAmount)
    }

    /// An affordability verdict — the only kind a wallet-balance change may
    /// re-check without clearing something it does not own.
    var isFundsVerdict: Bool {
        switch self {
        case .insufficientFunds, .fundsStillConfirming: return true
        default: return false
        }
    }
}

// MARK: - SendAmountModel

class SendAmountModel: BaseAmountModel {
    override var isAllowedToContinue: Bool {
        super.isAllowedToContinue &&
            !canShowInsufficientFunds &&
            (DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet == false ||
                SyncingActivityMonitor.shared.state == .syncDone)
    }

    var canShowInsufficientFunds: Bool {
        let plainAmount = amount.plainAmount
        // The accounts a send can actually draw on, not the whole wallet:
        // `balance.spendable` also counts CoinJoin, which the funding pool
        // excludes by design, so gating on it accepts amounts the builder then
        // refuses with "insufficient unreserved core funds".
        let allAvailableFunds = SwiftDashSDKWalletState.shared.sendableDuffs
        return plainAmount > allAvailableFunds
    }

    /// Whether `canShowInsufficientFunds` refuses against the wallet's send
    /// pool. Only then can a shortfall be the wallet's coins still confirming;
    /// a subclass that gates on another balance (Coinbase) returns
    /// false so its refusals stay "Insufficient funds".
    var gatesOnWalletSendPool: Bool { true }

    private var syncingActivityMonitor: SyncingActivityMonitor { SyncingActivityMonitor.shared }

    init() {
        super.init()

        initializeSyncingActivityMonitor()
        observeSendableCeiling()
        observeVerdictInputs()
        checkAmountForErrors()
    }

    /// The ceiling can move while this screen is open and the amount is
    /// untouched — a pooled read landing for the first time, coins confirming,
    /// or recovering from an outage and replacing the wallet-wide fallback
    /// with a much smaller transparent balance. `BaseAmountModel`'s balance
    /// subscription only refreshes `walletBalance`, and the view refreshes its
    /// button off `$amount`, so nothing revalidates an amount typed before the
    /// move.
    ///
    /// Both inputs matter, not just the pooled one: through a persistent pooled
    /// outage that value stays `nil` and `removeDuplicates` swallows every
    /// repeat, while `balance` keeps moving the fallback ceiling underneath.
    /// Deduplicating the RESOLVED ceiling instead reacts to whichever half
    /// changed, and still ignores updates that leave it where it was.
    ///
    /// Only a ceiling move re-judges here, not every verdict input: these
    /// screens present each assigned error (dropping a progress indicator and
    /// re-enabling Continue), so re-judging on every balance event is a hazard
    /// of its own. Coins that confirm raise the ceiling, which is what clears
    /// a "still confirming" note; `observeVerdictInputs` keeps a shown funds
    /// verdict current in between.
    private func observeSendableCeiling() {
        SwiftDashSDKWalletState.shared.sendableCeiling
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, Self.ceilingMoveRechecks(self.error) else { return }
                self.error = nil
                self.checkAmountForErrors()
                self.validationDidChangeHandler?()
            }
            .store(in: &cancellableBag)
    }

    /// Whether a shortfall reads as "still confirming" or "Insufficient
    /// funds" also follows the fee reserve and whether the pooled figure is
    /// known, which can move without the ceiling. While a funds verdict is
    /// up, every verdict input re-judges the amount, and the error is
    /// re-presented only when the refusal it would show differs.
    private func observeVerdictInputs() {
        SwiftDashSDKWalletState.shared.sendVerdictInputsPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self,
                      let shown = self.error as? SendAmountError,
                      shown.isFundsVerdict,
                      Self.verdictInputsRefresh(shown: shown, refreshed: self.gateRefusal())
                else { return }
                self.error = nil
                self.checkAmountForErrors()
                self.validationDidChangeHandler?()
            }
            .store(in: &cancellableBag)
    }

    /// Whether a re-judged refusal replaces the `shown` one: only a shown
    /// funds verdict, and only when the refusal now differs from it.
    static func verdictInputsRefresh(shown: SendAmountError, refreshed: SendAmountError?) -> Bool {
        shown.isFundsVerdict && refreshed != shown
    }

    /// Whether a moved ceiling may re-judge the amount over `error`: only when
    /// there is none or it is a funds verdict, the one thing the ceiling
    /// decides. Anything else — a Max explanation that `checkAmountForErrors`
    /// never sets again, a subclass's own failure such as a Coinbase API
    /// error — survives the ceiling move. (A sync-state change still re-checks
    /// unconditionally, as it did before.)
    static func ceilingMoveRechecks(_ error: Error?) -> Bool {
        guard let error else { return true }
        return (error as? SendAmountError)?.isFundsVerdict == true
    }

    /// This model's gate on the amount on screen: `nil` when it fits, else the
    /// refusal to show. The gate itself holds nothing back for the fee, but the
    /// build will: the verdict keeps the fee reserve, so "wait" is only said
    /// when the amount can actually be sent once the coins confirm.
    private func gateRefusal() -> SendAmountError? {
        guard canShowInsufficientFunds else { return nil }
        guard gatesOnWalletSendPool else { return .insufficientFunds }
        let state = SwiftDashSDKWalletState.shared
        let ceilingDuffs = state.sendableDuffs
        let verdict = state.sendVerdict(
            requestedDuffs: amount.plainAmount,
            ceilingDuffs: ceilingDuffs,
            reserveDuffs: SwiftDashSDKTransactionSender.maxSendFeeReserveDuffs())
        return SendAmountError(refusing: verdict, ceilingDuffs: ceilingDuffs) ?? .insufficientFunds
    }

    override func selectAllFunds() {
        auth { [weak self] isAuthenticated in
            if isAuthenticated {
                self?.selectAllFundsWithoutAuth()
            }
        }
    }

    internal func selectAllFundsWithoutAuth() {
        // Fee-aware max: spendable minus the send fee reserve (the app-wide
        // WalletBalance.maxSendable contract), not raw spendable — the latter
        // leaves no room for the fee, so the send fails to build.
        let allAvailableFunds = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()

        guard allAvailableFunds > 0 else {
            // A Max that can't fill anything must say why. Silently ignoring
            // the tap left the amount at 0 with no feedback, so an empty
            // balance, funds that are still confirming, and a balance too
            // small to also cover the fee were indistinguishable from a dead
            // button. Same three states, same wording, as the internal
            // transfer's Core Max.
            let state = SwiftDashSDKWalletState.shared
            let balance = state.balance
            error = SendAmountError.maxUnavailable(
                InternalTransferViewModel.coreZeroMaxMessage(
                    totalDuffs: balance?.total ?? 0,
                    confirmedSpendableDuffs: balance?.spendable ?? 0,
                    // Without this a CoinJoin-only wallet is told its balance
                    // is too small to cover the fee, which is not why Max is
                    // empty — the pool simply cannot draw on mixed coins.
                    excludedFromPoolDuffs: state.excludedFromSendPoolDuffs))
            return
        }

        updateCurrentAmountObject(with: allAvailableFunds)
    }

    override func checkAmountForErrors() {
        guard DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet == false ||
            SyncingActivityMonitor.shared.state == .syncDone
        else {
            error = SendAmountError.syncingChain
            return
        }

        error = gateRefusal()
    }

    /// The screen is shown over the lock screen. The PIN or biometric given this session does
    /// not count there: the wallet stays locked until the lock screen itself is unlocked.
    var onLockScreen = false

    /// The balance is shown without a prompt only while the wallet is unlocked.
    var isUnlocked: Bool {
        AuthenticationService.shared.didAuthenticate && !onLockScreen
    }

    internal func auth(completionBlock: @escaping ((Bool) -> Void)) {
        let authManager = AuthenticationService.shared

        if isUnlocked {
            completionBlock(true)
        }
        else {
            authManager.authenticate(withPrompt: nil,
                                     usingBiometricAuthentication: true,
                                     alertIfLockout: true) { authenticatedOrSuccess, _, _ in
                completionBlock(authenticatedOrSuccess)
            }
        }
    }

    deinit {
        syncingActivityMonitor.remove(observer: self)
    }
}

// MARK: SyncingActivityMonitorObserver

extension SendAmountModel: SyncingActivityMonitorObserver {
    private func initializeSyncingActivityMonitor() {
        syncingActivityMonitor.add(observer: self)
    }

    func syncingActivityMonitorProgressDidChange(_ progress: Double) { }

    func syncingActivityMonitorStateDidChange(previousState: SyncingActivityMonitor.State, state: SyncingActivityMonitor.State) {
        checkAmountForErrors()
    }
}
