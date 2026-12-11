//
//  SwiftDashSDKWalletSending.swift
//  DashWallet
//
//  BIP70 Layer 6 adapter — implements the protocol-core `WalletSending` over the funded
//  SwiftDashSDK wallet (`SwiftDashSDKTransactionSender`).
//
//  `buildSignedTransaction` builds + signs only; the built `FinalizedCoreTransaction` and the
//  wallet and network that signed it ride inside `PreparedSend.sdkTransaction` (opaque
//  `AnyObject` — the protocol core stays Foundation-only) until `broadcast(_:)` submits it.
//  `ensureSendable` and `broadcast` refuse it once another wallet or network is active.
//  Discarding a prepared send abandons the build and releases its reserved inputs (the
//  handle's deinit), so a POST-failure retry that rebuilds cannot double-select. `BIP70PaymentService.confirmAndSend` uses the final
//  BIP70-correct ordering: build/sign → Payment/ACK → broadcast.
//

import Foundation
import SwiftDashSDK

private let logger = AppLogger(category: "bip70-wallet-sending")

final class SwiftDashSDKWalletSending: WalletSending {

    /// What `PreparedSend.sdkTransaction` carries: the built transaction and its signer.
    final class SignedTransaction {
        let signer: SwiftDashSDKTransactionSender.SendSigner
        /// Submits the transaction through `broadcast(_:signedBy:)` with `signer`.
        let submit: () throws -> CoreTransactionBroadcastOutcome

        init(tx: FinalizedCoreTransaction, signer: SwiftDashSDKTransactionSender.SendSigner) {
            self.signer = signer
            self.submit = { try SwiftDashSDKTransactionSender.broadcast(tx, signedBy: signer) }
        }

        #if DEBUG
        /// Test seam: a `FinalizedCoreTransaction` cannot be built outside the SDK. Debug-only.
        init(signer: SwiftDashSDKTransactionSender.SendSigner,
             submit: @escaping () throws -> CoreTransactionBroadcastOutcome) {
            self.signer = signer
            self.submit = submit
        }
        #endif
    }

    /// What `Confirmation.signingContext` carries: the wallet and network active at prepare,
    /// nil when no wallet was bound (its build refuses). `networkMatches` is false when the
    /// active network was no longer the one the request was decoded for.
    final class SigningContext {
        let signer: SwiftDashSDKTransactionSender.SendSigner?
        let networkMatches: Bool

        init(signer: SwiftDashSDKTransactionSender.SendSigner?, networkMatches: Bool = true) {
            self.signer = signer
            self.networkMatches = networkMatches
        }
    }

    func captureSigningContext(for network: PaymentNetwork) async -> AnyObject {
        await MainActor.run {
            let signer = SwiftDashSDKTransactionSender.activeSigner()
            return SigningContext(
                signer: signer,
                networkMatches: Self.networkMatches(
                    selected: try? PaymentNetworkResolver.current(),
                    signerNetwork: signer?.network,
                    request: network))
        }
    }

    /// Whether the request's outputs were decoded for the network the wallet will sign on: both
    /// the selected network and the captured wallet's own (which lags the selection during a
    /// switch). With no wallet captured, the build refuses as `openedWithoutWallet` instead.
    static func networkMatches(selected: PaymentNetwork?, signerNetwork: Network?, request: PaymentNetwork) -> Bool {
        guard selected == request else { return false }
        guard let signerNetwork else { return true }
        return paymentNetwork(signerNetwork) == request
    }

    static func paymentNetwork(_ network: Network) -> PaymentNetwork? {
        switch network {
        case .mainnet: return .mainnet
        case .testnet: return .testnet
        case .devnet: return .devnet
        case .regtest: return nil
        }
    }

    func buildSignedTransaction(recipients: [(address: String, amountDuffs: UInt64)],
                                signingContext: AnyObject) async throws -> PreparedSend {
        guard let context = signingContext as? SigningContext else {
            throw SwiftDashSDKTransactionSender.SendError.invalidInput("Confirmation carries no signing context")
        }
        // The network switched between decoding the request and capturing the wallet: the
        // outputs were decoded for the other network.
        guard context.networkMatches else {
            logger.info("BIP70: send refused — the network changed while the request was prepared")
            throw BIP70Error.walletChanged
        }
        // No wallet was bound when the request was prepared, so this confirmation has nothing to
        // send from even once one is (a retry of the same confirmation would fail the same way).
        guard let expected = context.signer else {
            logger.info("BIP70: send refused — no wallet was bound when the request was prepared")
            throw BIP70Error.openedWithoutWallet
        }
        do {
            try SwiftDashSDKTransactionSender.ensureSignerActive(expected)
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {
            throw BIP70Error.walletChanged
        }
        let (tx, txHash, signer) = try SwiftDashSDKTransactionSender.buildAndSign(recipients: recipients)
        // The build reads the active wallet again; one that is not the prepared request's is
        // refused. Dropping `tx` abandons the build and releases its inputs.
        guard signer.walletId == expected.walletId, signer.network == expected.network else {
            throw BIP70Error.walletChanged
        }
        return PreparedSend(
            txData: try tx.serializedData(), fee: tx.fee, txHashDisplay: txHash,
            sdkTransaction: SignedTransaction(tx: tx, signer: signer))
    }

    func ensureSendable(_ prepared: PreparedSend) async throws {
        let signed = try Self.signedTransaction(in: prepared)
        do {
            try SwiftDashSDKTransactionSender.ensureSignerActive(signed.signer)
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {
            throw BIP70Error.walletChanged
        }
    }

    func broadcast(_ prepared: PreparedSend) async throws -> String {
        let signed = try Self.signedTransaction(in: prepared)
        let outcome: CoreTransactionBroadcastOutcome
        do {
            outcome = try signed.submit()
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {
            throw BIP70Error.walletChanged
        }
        do {
            _ = try SwiftDashSDKTransactionSender.requireAccepted(outcome)
        } catch SwiftDashSDKTransactionSender.SendError.transactionStatusUnknown(_, let reason) {
            // "Unknown" is not "failed": the SDK's acceptance detector only watches for a
            // relay-back from the withheld peer, so a transaction that is already in the
            // mempool (and even InstantLocked) lands here whenever no peer echoes it back in
            // time. Carry the app-computed tx hash out with the error so the caller can
            // record the spend it just made instead of losing it. Rejections keep throwing
            // `SendError.transactionRejected` unchanged.
            throw BIP70Error.broadcastOutcomeUnknown(txHashDisplay: prepared.txHashDisplay, reason: reason)
        }
        // Return contract is the display-order txid hex; keep the deterministic
        // app-computed value (the sender logs the SDK-reported txid alongside).
        return prepared.txHashDisplay.map { String(format: "%02x", $0) }.joined()
    }

    private static func signedTransaction(in prepared: PreparedSend) throws -> SignedTransaction {
        guard let signed = prepared.sdkTransaction as? SignedTransaction else {
            throw SwiftDashSDKTransactionSender.SendError.invalidInput(
                "PreparedSend carries no SDK transaction handle")
        }
        return signed
    }
}
