//
//  Created by Claude Code
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import SwiftDashSDK
import SwiftUI

/// Where the operator BLS key for an unban comes from.
enum UnbanOperatorKeySource {
    /// Wallet-owned masternode: the SDK derives the key at the record's
    /// resolved `operatorKeyIndex` through the mnemonic resolver.
    case wallet(operatorKeyIndex: UInt32)
    /// Tracked masternode: the vaulted operator key text signs.
    case tracked(vault: TrackedMasternodeKeyVaulting)
}

/// The unban (ProUpServTx) flow for one PoSe-banned masternode: fee-funding
/// preflight (with the guided shielded-pool top-up when the wallet has no
/// spendable DASH), the evonode P2P port and operator-payout inputs, the
/// authenticated submit, and the persisted pending step that survives the
/// minutes-long withdrawal settlement. Owns every SDK call; the sheet only
/// renders and forwards actions.
@MainActor
final class MasternodeUnbanViewModel: ObservableObject {

    enum Phase: Equatable {
        /// Enough spendable DASH for the network fee — ready to submit.
        case ready
        /// No spendable DASH for the fee; offer the shielded top-up.
        case needsFunds
        /// The shielded→L1 withdrawal is proving/broadcasting.
        case toppingUp
        /// Withdrawal submitted; the L1 payout settles through the Platform
        /// withdrawal queue (minutes). Polling the spendable balance.
        case waitingForFunds
        case submitting
        /// Built and signed, waiting for the user to look it over. Only
        /// reachable with `reviewBeforeBroadcast` on.
        case previewing
        /// The ProUpServTx was broadcast and accepted (display-order txid).
        case submitted(txidHex: String)
    }

    /// The prepared ProUpServTx as the review step renders it — decoded from
    /// the very bytes that will be broadcast, never re-derived from the form.
    struct Preview {
        let feeDuffs: UInt64
        let sizeBytes: Int
        let inputCount: Int
        let outputs: [(address: String, amountDuffs: UInt64)]
        let payloadFields: [RawTransactionDetails.PayloadField]
        let rawHex: String
    }

    /// The operator key an unban signs with, resolved from `keySource`.
    enum OperatorKey {
        case walletIndex(UInt32)
        case tracked(keyText: String)
    }

    /// The fields of one ProUpServTx.
    struct UpdateRequest {
        let walletId: Data
        let proTxHash: Data
        let operatorKey: OperatorKey
        let platformP2PPort: UInt16?
        let operatorPayoutAddress: String?
    }

    /// A built and signed ProUpServTx, held for the review step or sent at once.
    struct ReviewedTransaction {
        /// Decodes the signed bytes for the review step; only the review step calls it.
        let makePreview: () throws -> Preview
        /// Submits it through `broadcast(_:signedBy:)` with the signer captured before the PIN.
        let send: () throws -> CoreTransactionBroadcastOutcome
    }

    /// The SDK call of `performUpdate`, injected so tests can run it without a wallet.
    struct Operations {
        /// Builds and signs only; the result is sent with `broadcast(_:signedBy:)`.
        var prepareUpdateService: @MainActor (UpdateRequest, SwiftDashSDKTransactionSender.SendSigner) async throws -> ReviewedTransaction

        static var live: Operations { Operations(
            prepareUpdateService: { request, signer in
                let manager = try liveManager()
                let prepared: FinalizedCoreTransaction
                switch request.operatorKey {
                case .walletIndex(let index):
                    prepared = try await manager.masternodePrepareUpdateService(
                        walletId: request.walletId,
                        proTxHash: request.proTxHash,
                        operatorKeyIndex: index,
                        platformP2PPort: request.platformP2PPort,
                        operatorPayoutAddress: request.operatorPayoutAddress)
                case .tracked(let keyText):
                    prepared = try await manager.trackedMasternodePrepareUpdateService(
                        walletId: request.walletId,
                        proTxHash: request.proTxHash,
                        operatorKey: keyText,
                        platformP2PPort: request.platformP2PPort,
                        operatorPayoutAddress: request.operatorPayoutAddress)
                }
                return ReviewedTransaction(
                    makePreview: { try makePreview(from: prepared) },
                    send: { try SwiftDashSDKTransactionSender.broadcast(prepared, signedBy: signer) })
            }) }

        @MainActor
        private static func liveManager() throws -> PlatformWalletManager {
            guard let manager = SwiftDashSDKHost.shared.manager else {
                throw SwiftDashSDKTransactionSender.SendError.walletNotReady("PlatformWalletManager is not available")
            }
            return manager
        }
    }

    let record: PlatformMasternode
    let keySource: UnbanOperatorKeySource

    /// Evonode platform P2P port (D4: the masternode list doesn't carry it —
    /// user-editable, defaulting to Tenderdash's standard port).
    @Published var p2pPortText = "26656"
    /// Operator payout address — revealed only when the SDK reports the node
    /// pays an operator reward (D2: the payload replaces the payout script
    /// on-chain, so it must be confirmed explicitly, never defaulted).
    @Published var payoutAddressText = ""
    @Published private(set) var payoutAddressRequired = false

    /// Opt-in review step (owner request): off by default, so the ordinary
    /// unban stays one tap; on, the signed transaction is shown before it
    /// goes out.
    @Published var reviewBeforeBroadcast = false
    @Published private(set) var preview: Preview?

    /// The signed, reserved transaction behind `preview`. Held only between
    /// preparing and the user's decision; releasing it abandons the
    /// transaction and frees its inputs.
    private var prepared: ReviewedTransaction?

    @Published private(set) var phase: Phase = .ready
    @Published private(set) var errorText: String?
    /// A terminal outcome (unconfirmed broadcast, unsupported entry): the
    /// submit button stays hidden so the flow can't be retried into a
    /// double-spend or a repeat failure.
    @Published private(set) var terminal = false

    @Published private(set) var spendableDuffs: UInt64 = 0
    /// The largest amount a Shielded → Core withdrawal can deliver now, the
    /// pool fee and the Core fee already taken off
    /// (`ShieldedTransferCoordinator.spendCeilingCredits`). `nil` while the
    /// note set cannot be planned (mid-reconcile or unconfirmed notes).
    @Published private(set) var shieldedTopUpCeilingCredits: UInt64?
    @Published private(set) var isShieldedBalanceAvailable = false

    /// Drives the shielded→L1 top-up; same coordinator the transfer screens
    /// use, constructed per flow.
    let topUpCoordinator = ShieldedTransferCoordinator()

    /// Spendable floor that covers a ~500-byte ProUpServTx at the SDK's Core
    /// fee rate with room for a few more inputs: the fee of 1,000 bytes. A
    /// top-up of the size earlier versions requested still meets it.
    static var feeFloorDuffs: UInt64 { SwiftDashSDKTransactionSender.fee(forBytes: 1_000) }
    /// Shielded top-up amount: ten fee floors — small, but far above dust and
    /// enough for many unban fees.
    static var topUpDuffs: UInt64 { feeFloorDuffs * 10 }

    static var topUpCredits: UInt64 {
        topUpDuffs * EvonodeWithdrawalViewModel.creditsPerDuff
    }

    private var balancePollTask: Task<Void, Never>?
    private var shieldedBalanceObserver: AnyCancellable?

    init(record: PlatformMasternode, keySource: UnbanOperatorKeySource) {
        self.record = record
        self.keySource = keySource
        // `@Published` emits before it stores, and the coordinator finishes a
        // reconcile after publishing the balance: read the ceiling on the next
        // run-loop turn, once both are in place, as the transfer screens do.
        shieldedBalanceObserver = PlatformAddressSyncCoordinator.shared.$shieldedBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.shieldedTopUpCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal)
                self?.isShieldedBalanceAvailable = state.isAvailable
            }
        if let pending = PendingMasternodeUnbanStore.shared.pending(forProTxHash: record.proTxHash) {
            if let port = pending.platformP2PPort {
                p2pPortText = String(port)
            }
            if let payout = pending.operatorPayoutAddress {
                payoutAddressText = payout
                payoutAddressRequired = true
            }
        }
        // An unban sent (or possibly sent) a moment ago is not mined yet, so the list may still
        // show the node as banned: a second one would pay the fee twice.
        if SentMasternodeUnbanStore.shared.isHeld(proTxHash: record.proTxHash) {
            errorText = String(
                localized: "An unban for this masternode was sent, or may have been sent, less than an hour ago. Don't send another — check the masternode's status again in a few minutes.",
                comment: "Masternode unban: a previous unban for the node may still be on its way into a block")
            terminal = true
        }
    }

    var isEvonode: Bool { record.isEvonode }

    var p2pPort: UInt16? {
        // Port 0 parses but is not a usable service port — reject it so
        // canSubmit treats it like any other invalid entry.
        let port = UInt16(p2pPortText.trimmingCharacters(in: .whitespaces))
        return port == 0 ? nil : port
    }

    var canSubmit: Bool {
        guard !terminal else { return false }
        guard phase == .ready else { return false }
        if isEvonode && p2pPort == nil { return false }
        if payoutAddressRequired {
            let payout = payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payout.isEmpty, payout.isValidDashAddressForCurrentNetwork else { return false }
        }
        return true
    }

    var topUpAmountText: String {
        String(format: "%.4f DASH", Double(Self.topUpDuffs) / 100_000_000.0)
    }

    /// The withdrawal carries the top-up plus the Core fee and pays the pool
    /// fee on top (`ShieldedTransferCoordinator.performWithdraw`), so the
    /// offer needs a note-aware ceiling that covers the top-up.
    var canTopUp: Bool {
        Self.allowsTopUp(terminal: terminal, shieldedAvailable: isShieldedBalanceAvailable,
                         ceilingCredits: shieldedTopUpCeilingCredits)
    }

    /// An ended sheet moves no money: a top-up would only fund an unban it refuses.
    static func allowsTopUp(terminal: Bool, shieldedAvailable: Bool, ceilingCredits: UInt64?) -> Bool {
        guard !terminal, shieldedAvailable, let ceilingCredits else { return false }
        return ceilingCredits >= topUpCredits
    }

    /// Refresh the funding preflight: spendable L1 balance vs the fee floor,
    /// and the shielded balance the top-up offer is gated on. Re-entered by
    /// the balance poller while waiting for a top-up to land.
    func refreshFunding() {
        let balance = (try? SwiftDashSDKHost.shared.wallet?.balance()) ?? nil
        spendableDuffs = balance?.spendable ?? 0
        let shieldedState = PlatformAddressSyncCoordinator.shared.shieldedBalanceState
        shieldedTopUpCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal)
        isShieldedBalanceAvailable = shieldedState.isAvailable
        let next = Self.fundingPhase(
            from: phase, terminal: terminal, fundsCoverFee: spendableDuffs >= Self.feeFloorDuffs)
        if phase == .waitingForFunds, next == .ready { balancePollTask?.cancel() }
        phase = next
    }

    /// The funding preflight's next phase. An ended sheet stays as it is: no funding step to offer.
    static func fundingPhase(from phase: Phase, terminal: Bool, fundsCoverFee: Bool) -> Phase {
        guard !terminal else { return phase }
        switch phase {
        case .ready, .needsFunds:
            return fundsCoverFee ? .ready : .needsFunds
        case .waitingForFunds:
            return fundsCoverFee ? .ready : .waitingForFunds
        case .toppingUp, .submitting, .previewing, .submitted:
            return phase
        }
    }

    /// Restore the waiting state for a persisted pending unban (funds may
    /// still be in the withdrawal queue) — unless they already arrived.
    func resumePendingIfAny() {
        guard PendingMasternodeUnbanStore.shared.pending(forProTxHash: record.proTxHash) != nil else {
            refreshFunding()
            return
        }
        refreshFunding()
        if phase == .needsFunds {
            phase = .waitingForFunds
            startBalancePolling()
        }
    }

    // MARK: Top-up (D3: guided, resumable)

    /// Withdraw the buffer from the shielded pool to the wallet's own
    /// receive address and wait for the L1 payout. The coordinator withdraws
    /// `topUpCredits` plus the Core fee, so the address receives the
    /// `topUpAmountText` the sheet names. The intent persists only
    /// once the withdrawal was actually submitted (or its outcome is
    /// ambiguous, when the payout can still arrive) — persisting earlier
    /// would leave a phantom "Complete unban" behind if the app dies during
    /// the authentication prompt, with no payout ever coming.
    func topUpFromShielded() async {
        // Only from the step that offers it: a second tap while one runs starts nothing.
        guard phase == .needsFunds, canTopUp else { return }
        errorText = nil
        phase = .toppingUp

        await topUpCoordinator.performWithdraw(amountCredits: Self.topUpCredits)

        switch topUpCoordinator.phase {
        case .success, .submittedUnconfirmed:
            // `.submittedUnconfirmed` is non-retryable but the payout can
            // still arrive — same waiting posture, the poller decides.
            persistPending()
            phase = .waitingForFunds
            startBalancePolling()
        case .failed(let message):
            errorText = message
            phase = .needsFunds
        default:
            // Cancelled auth leaves the coordinator idle; nothing was sent
            // and nothing was persisted.
            phase = .needsFunds
        }
    }

    /// Polls until the top-up lands (the ViewModel deallocating ends the
    /// task at its next tick via the weak capture — no deinit needed).
    private func startBalancePolling() {
        balancePollTask?.cancel()
        balancePollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { return }
                self.refreshFunding()
                if self.phase != .waitingForFunds { return }
            }
        }
    }

    private func persistPending() {
        PendingMasternodeUnbanStore.shared.record(PendingMasternodeUnban(
            proTxHashHex: record.proTxHash.map { String(format: "%02x", $0) }.joined(),
            platformP2PPort: isEvonode ? p2pPort : nil,
            operatorPayoutAddress: payoutAddressRequired
                ? payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil,
            createdAt: Date()))
    }

    // MARK: Submit

    /// Authenticate and broadcast the ProUpServTx. On success the node
    /// returns to the valid list within a few blocks — the DML refresh flips
    /// the status badge.
    func submit() async {
        guard canSubmit else { return }
        // The wallet and network the unban is for. A switch while the PIN prompt is up is
        // refused after it, before anything is built.
        guard let signer = SwiftDashSDKTransactionSender.activeSigner() else {
            errorText = String(localized: "Wallet is not ready. Try again in a moment.", comment: "Masternode unban")
            return
        }
        errorText = nil
        // Leave `.ready` BEFORE suspending on authentication: `canSubmit`
        // requires `.ready`, so a second tap while the PIN prompt is up
        // can't start a duplicate submission.
        phase = .submitting

        let outcome = await AuthenticationGate.authenticate(
            biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled)
        guard outcome == .ok else {
            phase = .ready
            return
        }
        // Before the tracked key lookup, which reads the active network's keychain entries.
        do {
            try SwiftDashSDKTransactionSender.ensureSignerActive(signer)
        } catch {
            refuseWalletChanged()
            return
        }

        let operatorKey: OperatorKey
        switch keySource {
        case .wallet(let operatorKeyIndex):
            operatorKey = .walletIndex(operatorKeyIndex)
        case .tracked(let vault):
            guard let keyText = vault.key(for: record.proTxHash, role: .operator) else {
                errorText = String(
                    localized: "The operator key is missing from the keychain — re-add it and try again.",
                    comment: "Masternode unban")
                phase = .ready
                return
            }
            operatorKey = .tracked(keyText: keyText)
        }
        let request = UpdateRequest(
            walletId: signer.walletId,
            proTxHash: record.proTxHash,
            operatorKey: operatorKey,
            platformP2PPort: isEvonode ? p2pPort : nil,
            operatorPayoutAddress: payoutAddressRequired
                ? payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil)

        let reviewed: ReviewedTransaction
        do {
            reviewed = try await Self.performUpdate(request, signer: signer, operations: .live)
        } catch {
            failBuild(error, signer: signer)
            return
        }

        // With review on, stop at a signed transaction and show it; the
        // broadcast is a second, explicit decision.
        if reviewBeforeBroadcast {
            do {
                preview = try reviewed.makePreview()
            } catch {
                failBuild(error, signer: signer)
                return
            }
            prepared = reviewed
            phase = .previewing
        } else {
            send(reviewed, retryable: true)
        }
    }

    /// The step after the PIN prompt: builds and signs the ProUpServTx. Throws
    /// `SendError.signerChanged`, before anything is built, when `signer` (the wallet and network
    /// captured before the prompt) is no longer active. The result is sent with that signer
    /// (`broadcast(_:signedBy:)` checks it in one main-actor step with the submit), so a switch
    /// while the SDK builds refuses the send.
    static func performUpdate(
        _ request: UpdateRequest,
        signer: SwiftDashSDKTransactionSender.SendSigner,
        operations: Operations
    ) async throws -> ReviewedTransaction {
        try SwiftDashSDKTransactionSender.ensureSignerActive(signer)
        return try await operations.prepareUpdateService(request, signer)
    }

    /// A build or its preview failed, and nothing was sent. A failure while the wallet or network
    /// switched is that switch, not the SDK's error: a retry here would build for the new wallet.
    private func failBuild(_ error: Error, signer: SwiftDashSDKTransactionSender.SendSigner) {
        if (try? SwiftDashSDKTransactionSender.ensureSignerActive(signer)) == nil {
            refuseWalletChanged()
        } else if let error = error as? PlatformWalletError {
            handleSubmitError(error)
        } else {
            errorText = error.localizedDescription
            phase = .ready
        }
    }

    /// Another wallet or network became active after the unban was started, and nothing was
    /// sent. Terminal: the sheet belongs to the previous wallet's masternode.
    private func refuseWalletChanged() {
        DWLogger.log("Masternode unban refused: the active wallet or network changed")
        prepared = nil
        preview = nil
        errorText = String(
            localized: "The active wallet or network changed during the unban. Nothing was sent. To unban this masternode, switch back to its wallet and network and try again.",
            comment: "Masternode unban: another wallet or network became active between starting the unban and sending it")
        terminal = true
        phase = .ready
    }

    private func handleSubmitError(_ error: PlatformWalletError) {
        switch error {
        case .masternodeListUnavailable:
            errorText = String(
                localized: "The masternode list hasn't synced yet. Wait for sync to finish and try again.",
                comment: "Masternode unban")
            phase = .ready
        case .invalidParameter(let message, _) where message.contains("operator reward"):
            // TODO(platform-error-codes): the payout-address confirmation
            // is a generic invalid-parameter failure with no result code of
            // its own, so its text is matched.
            // D2: the node pays an operator reward, so the payout address
            // must be confirmed explicitly. Reveal the field; the Rust
            // message carries the reward percentage.
            payoutAddressRequired = true
            errorText = message
            phase = .ready
        default:
            errorText = error.errorDescription
            phase = .ready
        }
    }

    // MARK: Review before broadcasting

    /// Decode the signed bytes — the same inspector the transaction detail
    /// screen uses — so what is shown is what will be sent.
    private static func makePreview(
        from prepared: FinalizedCoreTransaction
    ) throws -> Preview {
        let bytes = try prepared.serializedData()
        let parsed = try ParsedRawTransaction(data: bytes)
        // Devnet shares testnet's address version bytes.
        let network: PaymentNetwork = WalletEnvironment.isMainnet ? .mainnet : .testnet
        let outputs = parsed.outputs.map { output in
            (address: ScriptAddressCodec.address(forScript: output.scriptPubKey, network: network)
                ?? String(localized: "Non-standard output", comment: "Masternode unban"),
             amountDuffs: output.valueDuffs)
        }
        return Preview(
            feeDuffs: prepared.fee,
            sizeBytes: bytes.count,
            inputCount: parsed.inputs.count,
            outputs: outputs,
            payloadFields: RawTransactionInspector.parsePayloadFields(
                type: parsed.type, payload: parsed.extraPayload, network: network),
            rawHex: bytes.map { String(format: "%02x", $0) }.joined())
    }

    /// Send the reviewed transaction.
    func broadcastReviewed() async {
        guard let transaction = prepared else { return }
        errorText = nil
        phase = .submitting
        prepared = nil
        send(transaction, retryable: false)
    }

    /// Sends a prepared ProUpServTx. Reuses the wallet's own broadcast path, so acceptance is
    /// classified exactly like an ordinary send. `retryable`: whether a failure known to have sent
    /// nothing leaves the sheet ready for another attempt (the one-tap unban) or ends it (the
    /// reviewed one, as before). A failure that may have sent always ends it.
    private func send(_ transaction: ReviewedTransaction, retryable: Bool) {
        do {
            // Refused, before it is submitted, if another wallet or network is active.
            let txid = try Self.sendHoldingNode(record.proTxHash, in: .shared) { try transaction.send() }
            PendingMasternodeUnbanStore.shared.clear(forProTxHash: record.proTxHash)
            preview = nil
            phase = .submitted(txidHex: txid)
        } catch {
            switch Self.sendFailure(error) {
            case .walletChanged:
                refuseWalletChanged()
            case .notSent:
                // A rejection released the reservation; nothing went out.
                preview = nil
                errorText = error.localizedDescription
                terminal = !retryable
                phase = .ready
            case .refused:
                // Nothing went out, and the wallet does not allow running it again.
                preview = nil
                errorText = error.localizedDescription
                terminal = true
                phase = .ready
            case .mayHaveBeenSent:
                // The transaction may be on the network, so a retry risks paying twice.
                // Terminal — the DML refresh tells. Cleared in the step whose broadcast
                // passed the signer check, so the key is still this wallet's.
                PendingMasternodeUnbanStore.shared.clear(forProTxHash: record.proTxHash)
                preview = nil
                errorText = Self.wasSubmitted(error)
                    ? String(
                        localized: "The unban was sent but its result couldn't be confirmed. Don't retry — check the masternode's status again in a few minutes.",
                        comment: "Masternode unban")
                    : String(
                        localized: "The unban may have been sent, and its result couldn't be confirmed. Don't retry — check the masternode's status again in a few minutes.",
                        comment: "Masternode unban: an error after which the broadcast may have reached the network")
                terminal = true
                phase = .ready
            }
        }
    }

    /// Whether the broadcast went out and only the network's verdict is missing (the send's own
    /// unknown outcome, worded as on develop).
    private static func wasSubmitted(_ error: Error) -> Bool {
        if case SwiftDashSDKTransactionSender.SendError.transactionStatusUnknown = error { return true }
        return false
    }

    /// Whether a send's end holds the node in `SentMasternodeUnbanStore`: a success (`nil`) or a
    /// failure that may have sent. A wallet change or a send known to have sent nothing does not.
    static func holdsNode(after failure: SendFailure?) -> Bool {
        switch failure {
        case nil, .mayHaveBeenSent?: return true
        case .walletChanged?, .notSent?, .refused?: return false
        }
    }

    /// Sends with the node held from before the submit, so an app killed while the broadcast
    /// waits for the network still finds the hold on relaunch. The hold is lifted, through the
    /// key it was written under, only when nothing went out. Returns the accepted txid.
    static func sendHoldingNode(
        _ proTxHash: Data,
        in store: SentMasternodeUnbanStore,
        _ send: () throws -> CoreTransactionBroadcastOutcome
    ) throws -> String {
        let hold = store.record(proTxHash: proTxHash)
        do {
            return try SwiftDashSDKTransactionSender.requireAccepted(send())
        } catch {
            if !holdsNode(after: sendFailure(error)) { store.release(hold) }
            throw error
        }
    }

    enum SendFailure: Equatable {
        /// Refused before the submit: another wallet or network is active.
        case walletChanged
        /// Nothing went out: a network rejection, or a refusal before the submit; may be retried.
        case notSent
        /// Nothing went out, and the wallet does not allow running it again.
        case refused
        /// The transaction may be on the network.
        case mayHaveBeenSent
    }

    /// How a send failure ends, by what is known to have gone out. An SDK error carries the
    /// wallet's own answer (`payment.delivery`); only `.notSent` proves nothing left. The send's
    /// own errors are named; anything else may come after the submit.
    static func sendFailure(_ error: Error) -> SendFailure {
        if let walletError = error as? PlatformWalletError {
            switch walletError.payment?.delivery {
            case .notSent?: return walletError.payment?.isRetryable == true ? .notSent : .refused
            case .maybeSent?, .lockHeld?, nil: return .mayHaveBeenSent
            }
        }
        guard let error = error as? SwiftDashSDKTransactionSender.SendError else { return .mayHaveBeenSent }
        switch error {
        case .signerChanged:
            return .walletChanged
        // A network rejection may be tried again as a new transaction, as the standard send allows
        // (the SDK's "not retryable" on a rejection is about that same transaction).
        case .transactionRejected, .walletNotReady:
            return .notSent
        case .transactionStatusUnknown, .invalidInput, .invalidSwapMemo, .coinJoinMoveQuoteStale:
            return .mayHaveBeenSent
        }
    }

    /// Discard a reviewed transaction the user decided not to send. Dropping
    /// the token abandons it and releases its inputs.
    func discardReviewed() {
        prepared = nil
        preview = nil
        errorText = nil
        phase = .ready
    }
}
