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
    private var prepared: FinalizedCoreTransaction?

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
    /// A transfer holds the Shielded balance (the sync owner's published hold): no top-up from it.
    @Published private(set) var isShieldedHeld = false
    /// Why the Shielded balance is held, for the sheet's note; nil when it is not.
    @Published private(set) var shieldedHoldReason: ShieldedHoldReason?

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
    private var shieldedHoldObserver: AnyCancellable?

    init(record: PlatformMasternode, keySource: UnbanOperatorKeySource) {
        self.record = record
        self.keySource = keySource
        // `@Published` emits before it stores, and the coordinator finishes a
        // reconcile after publishing the balance: read the ceiling on the next
        // run-loop turn, once both are in place, as the transfer screens do.
        shieldedBalanceObserver = PlatformAddressSyncCoordinator.shared.$shieldedBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.shieldedTopUpCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal, account: 0)
                self?.isShieldedBalanceAvailable = state.isAvailable
            }
        // The hold as it stands now, so the sheet never offers a held top-up for a turn.
        isShieldedHeld = PlatformAddressSyncCoordinator.shared.shieldedHolds.isHeld(0)
        shieldedHoldReason = PlatformAddressSyncCoordinator.shared.shieldedHolds.reason(of: 0)
        // On the next turn, once the sync owner stores the hold read the ceiling checks: a hold's end reads it again.
        shieldedHoldObserver = PlatformAddressSyncCoordinator.shared.$shieldedHolds
            .receive(on: RunLoop.main)
            .sink { [weak self] holds in
                self?.isShieldedHeld = holds.isHeld(0)
                self?.shieldedHoldReason = holds.reason(of: 0)
                self?.shieldedTopUpCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal, account: 0)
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
        Self.canTopUp(available: isShieldedBalanceAvailable, ceilingCredits: shieldedTopUpCeilingCredits, held: isShieldedHeld)
    }

    /// Whether the top-up from Shielded can be offered: a read balance whose note-aware ceiling covers it, and no
    /// transfer holding it.
    static func canTopUp(available: Bool, ceilingCredits: UInt64?, held: Bool) -> Bool {
        guard available, !held, let ceilingCredits else { return false }
        return ceilingCredits >= topUpCredits
    }

    /// Refresh the funding preflight: spendable L1 balance vs the fee floor,
    /// and the shielded balance the top-up offer is gated on. Re-entered by
    /// the balance poller while waiting for a top-up to land.
    func refreshFunding() {
        let balance = (try? SwiftDashSDKHost.shared.wallet?.balance()) ?? nil
        spendableDuffs = balance?.spendable ?? 0
        let shieldedState = PlatformAddressSyncCoordinator.shared.shieldedBalanceState
        shieldedTopUpCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: .withdrawal, account: 0)
        isShieldedBalanceAvailable = shieldedState.isAvailable
        switch phase {
        case .ready, .needsFunds:
            phase = spendableDuffs >= Self.feeFloorDuffs ? .ready : .needsFunds
        case .waitingForFunds where spendableDuffs >= Self.feeFloorDuffs:
            phase = .ready
            balancePollTask?.cancel()
        default:
            break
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
        errorText = nil
        phase = .toppingUp

        await topUpCoordinator.performWithdraw(amountCredits: Self.topUpCredits, sourceAccount: 0)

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
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            errorText = String(localized: "Wallet is not ready. Try again in a moment.",
                comment: "Error message when the wallet is still loading and the action cannot start yet (masternode tools, voting keys). The user should retry shortly.")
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

        let port = isEvonode ? p2pPort : nil
        let payout = payoutAddressRequired
            ? payoutAddressText.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        // With review on, stop at a signed transaction and show it; the
        // broadcast is a second, explicit decision.
        guard !reviewBeforeBroadcast else {
            await prepareForReview(
                manager: manager, walletId: walletId, port: port, payout: payout)
            return
        }

        do {
            let txid: Data
            switch keySource {
            case .wallet(let operatorKeyIndex):
                txid = try await manager.masternodeUpdateService(
                    walletId: walletId,
                    proTxHash: record.proTxHash,
                    operatorKeyIndex: operatorKeyIndex,
                    platformP2PPort: port,
                    operatorPayoutAddress: payout)
            case .tracked(let vault):
                guard let keyText = vault.key(for: record.proTxHash, role: .operator) else {
                    errorText = String(
                        localized: "The operator key is missing from the keychain — re-add it and try again.",
                        comment: "Masternodes › Unban sheet: error when the operator key needed to sign the unban is not in the device's keychain (secure key storage).")
                    phase = .ready
                    return
                }
                txid = try await manager.trackedMasternodeUpdateService(
                    walletId: walletId,
                    proTxHash: record.proTxHash,
                    operatorKey: keyText,
                    platformP2PPort: port,
                    operatorPayoutAddress: payout)
            }
            PendingMasternodeUnbanStore.shared.clear(forProTxHash: record.proTxHash)
            let displayHex = txid.reversed().map { String(format: "%02x", $0) }.joined()
            phase = .submitted(txidHex: displayHex)
        } catch let error as PlatformWalletError {
            handleSubmitError(error)
        } catch {
            errorText = error.localizedDescription
            phase = .ready
        }
    }

    private func handleSubmitError(_ error: PlatformWalletError) {
        switch error {
        case .transactionBroadcastUnconfirmed:
            // Ambiguous outcome: the transaction may be on the network, so a
            // retry risks paying twice. Terminal — the DML refresh tells.
            PendingMasternodeUnbanStore.shared.clear(forProTxHash: record.proTxHash)
            errorText = String(
                localized: "The unban was sent but its result couldn't be confirmed. Don't retry — check the masternode's status again in a few minutes.",
                comment: "Masternodes › Unban sheet: error when the unban transaction was sent but its outcome could not be confirmed.")
            terminal = true
            phase = .ready
        case .masternodeListUnavailable:
            errorText = String(
                localized: "The masternode list hasn't synced yet. Wait for sync to finish and try again.",
                comment: "Masternodes › Unban sheet: error when the wallet has not finished downloading the network's masternode list.")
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

    /// Build and sign the ProUpServTx without sending it, then decode the
    /// exact bytes for the review step. The signed transaction holds its
    /// funding inputs reserved until it is broadcast or discarded.
    private func prepareForReview(
        manager: PlatformWalletManager,
        walletId: Data,
        port: UInt16?,
        payout: String?
    ) async {
        do {
            let prepared: FinalizedCoreTransaction
            switch keySource {
            case .wallet(let operatorKeyIndex):
                prepared = try await manager.masternodePrepareUpdateService(
                    walletId: walletId,
                    proTxHash: record.proTxHash,
                    operatorKeyIndex: operatorKeyIndex,
                    platformP2PPort: port,
                    operatorPayoutAddress: payout)
            case .tracked(let vault):
                guard let keyText = vault.key(for: record.proTxHash, role: .operator) else {
                    errorText = String(
                        localized: "The operator key is missing from the keychain — re-add it and try again.",
                        comment: "Masternodes › Unban sheet: error when the operator key needed to sign the unban is not in the device's keychain (secure key storage).")
                    phase = .ready
                    return
                }
                prepared = try await manager.trackedMasternodePrepareUpdateService(
                    walletId: walletId,
                    proTxHash: record.proTxHash,
                    operatorKey: keyText,
                    platformP2PPort: port,
                    operatorPayoutAddress: payout)
            }
            preview = try Self.makePreview(from: prepared)
            self.prepared = prepared
            phase = .previewing
        } catch let error as PlatformWalletError {
            handleSubmitError(error)
        } catch {
            errorText = error.localizedDescription
            phase = .ready
        }
    }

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
                ?? String(localized: "Non-standard output",
                    comment: "Masternodes › Unban sheet: shown instead of an address in the transaction preview for an output paying to a script without one."),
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

    /// Send the reviewed transaction. Reuses the wallet's own broadcast
    /// path, so acceptance is classified exactly like an ordinary send.
    func broadcastReviewed() async {
        guard let transaction = prepared else { return }
        errorText = nil
        phase = .submitting
        prepared = nil
        do {
            // No signer check yet: dashwallet-ios#1624.
            let outcome = try SwiftDashSDKTransactionSender.broadcast(transaction, signedBy: nil)
            let txid = try SwiftDashSDKTransactionSender.requireAccepted(outcome)
            PendingMasternodeUnbanStore.shared.clear(forProTxHash: record.proTxHash)
            preview = nil
            phase = .submitted(txidHex: txid)
        } catch {
            // The handle is consumed either way: a rejected broadcast
            // released its reservation, an ambiguous one keeps it. Neither
            // may be re-sent from here — prepare again for a fresh attempt.
            preview = nil
            errorText = error.localizedDescription
            terminal = true
            phase = .ready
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
