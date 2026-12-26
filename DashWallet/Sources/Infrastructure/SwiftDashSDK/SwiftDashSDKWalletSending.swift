//
//  SwiftDashSDKWalletSending.swift
//  DashWallet
//
//  BIP70 Layer 6 adapter — implements the protocol-core `WalletSending` over the funded
//  SwiftDashSDK wallet (`SwiftDashSDKTransactionSender`).
//
//  `buildSignedTransaction` builds + signs only; the built `FinalizedCoreTransaction` and its
//  signer ride inside `PreparedSend.sdkTransaction` (opaque `AnyObject` — the protocol core stays
//  Foundation-only) until `broadcast(_:)` submits it, refused if another wallet or network
//  became active since the build. Discarding a prepared send abandons the
//  build and releases its reserved inputs (the handle's deinit), so a POST-failure retry that
//  rebuilds cannot double-select. `BIP70PaymentService.confirmAndSend` uses the final
//  BIP70-correct ordering: build/sign → Payment/ACK → broadcast.
//

import Foundation
import SwiftDashSDK

final class SwiftDashSDKWalletSending: WalletSending {

    /// The built transaction with the wallet and network that signed it, carried as `PreparedSend.sdkTransaction`:
    /// the broadcast refuses it if another wallet or network became active since the build (`signerChanged`).
    private final class SignedBuild {
        let transaction: FinalizedCoreTransaction
        let signer: SwiftDashSDKTransactionSender.SendSigner

        init(transaction: FinalizedCoreTransaction, signer: SwiftDashSDKTransactionSender.SendSigner) {
            self.transaction = transaction
            self.signer = signer
        }
    }

    func buildSignedTransaction(recipients: [(address: String, amountDuffs: UInt64)]) async throws -> PreparedSend {
        let (tx, txHash, signer) = try SwiftDashSDKTransactionSender.buildAndSign(recipients: recipients)
        return PreparedSend(
            txData: try tx.serializedData(), fee: tx.fee, txHashDisplay: txHash,
            sdkTransaction: SignedBuild(transaction: tx, signer: signer))
    }

    func refuseIfSignerChanged(_ prepared: PreparedSend) throws {
        try SwiftDashSDKTransactionSender.ensureSignerActive(try Self.signedBuild(of: prepared).signer)
    }

    /// Only a build of this adapter, with its signer: no transaction goes out unchecked.
    private static func signedBuild(of prepared: PreparedSend) throws -> SignedBuild {
        guard let built = prepared.sdkTransaction as? SignedBuild else {
            throw SwiftDashSDKTransactionSender.SendError.invalidInput(
                "PreparedSend carries no SDK transaction handle")
        }
        return built
    }

    func broadcast(_ prepared: PreparedSend) async throws -> String {
        let built = try Self.signedBuild(of: prepared)
        let outcome = try SwiftDashSDKTransactionSender.broadcast(built.transaction, signedBy: built.signer)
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
}
