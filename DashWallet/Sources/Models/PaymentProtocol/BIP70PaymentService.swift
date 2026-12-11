//
//  BIP70PaymentService.swift
//  DashWallet
//
//  BIP70 payment-protocol — orchestrator (Layer 5).
//
//  The only layer that knows the *whole* flow: fetch → verify → network-match → expiry →
//  resolve outputs → confirm → build/sign → broadcast → POST Payment → ACK. It drives L1–L4
//  and the injected wallet/receive/auth dependencies, replacing DashSync's
//  `DSTransactionManager confirmProtocolRequest:` orchestration and routing the spend through
//  the funded SwiftDashSDK wallet.
//
//  Pure: Foundation only. No UIKit / SwiftDashSDK / DS*/DW* / DWEnvironment. The wallet,
//  receive-address, and PIN/biometric auth arrive via the three protocols below; the active
//  network arrives as a `PaymentNetwork` token resolved at the L5/L6 boundary.
//
//  Spend-safety invariant: `prepareForConfirmation` NEVER builds and NEVER spends — building
//  and broadcasting happen ONLY inside `confirmAndSend`. No consumer can move money before it
//  explicitly calls `confirmAndSend`.
//
//  Ordering: build+sign → broadcast → POST Payment (best-effort, soft-fail because the coins
//  have already moved by POST time). The SDK build/broadcast split is real (`buildSignedTransaction`
//  returns a held tx; `broadcast(_:)` submits it), so the BIP70-correct build → POST → broadcast
//  reorder is now unblocked — a localized reorder inside `confirmAndSend` plus promoting POST
//  failures to a hard throw (see the TODO there). The `WalletSending` seam is shaped for that flip.
//

import Foundation

private let logger = AppLogger(category: "bip70-payment-service")

// MARK: - Injected dependencies (implemented in L6 over the real SDK/app surfaces)

/// Build/sign/broadcast over the funded SwiftDashSDK wallet.
protocol WalletSending {
    /// The active wallet and network now, as an opaque token for `buildSignedTransaction`.
    /// nil when no wallet is bound.
    func captureSigningContext() async -> AnyObject?
    /// Build + sign a multi-recipient tx. Does NOT broadcast — the returned `PreparedSend`
    /// carries the built transaction handle for a later `broadcast(_:)`. Throws
    /// `BIP70Error.walletChanged`, building nothing, unless the wallet and network of
    /// `signingContext` are still the active ones.
    func buildSignedTransaction(recipients: [(address: String, amountDuffs: UInt64)],
                                signingContext: AnyObject) async throws -> PreparedSend
    /// Throws `BIP70Error.walletChanged` when the wallet or network that signed `prepared` is
    /// no longer the active one. Run before the signed bytes go to the merchant.
    func ensureSendable(_ prepared: PreparedSend) async throws
    /// Broadcast a previously-prepared tx; returns the display-order txid hex. Throws
    /// `BIP70Error.walletChanged`, without submitting, when the signer is no longer active.
    func broadcast(_ prepared: PreparedSend) async throws -> String
}

/// The wallet's own next receive address, for `Payment.refund_to`. nil ⇒ send empty refund_to.
protocol ReceiveAddressProviding {
    func receiveAddress() -> String?
}

/// PIN / biometric gate for a send of `spendAmount` duffs. Returns on success; throws
/// `BIP70Error.authCancelled` on user cancel.
protocol SendAuthorizing {
    func authorize(spendAmount: UInt64) async throws
}

// MARK: - Single-use guard

/// One-shot send claim shared across copies of a `Confirmation`. `Confirmation` is a value type,
/// but this guard is a reference, so every copy (e.g. the reused `BIP70ConfirmationBox` on an
/// interactive retry) shares one claim — letting `confirmAndSend` reject a second send (a
/// concurrent double-tap, or a re-tap after a successful spend) while a fresh (headless)
/// `Confirmation` always starts unclaimed. Foundation-only; iOS-14-safe (manual `NSLock`).
final class BIP70SendGuard {
    private let lock = NSLock()
    private var claimed = false

    /// Atomically claims the single send slot. Throws `.alreadySent` if it is already claimed.
    func begin() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { throw BIP70Error.alreadySent }
        claimed = true
    }

    /// Releases the claim so a pre-spend failure can be retried on the same `Confirmation`.
    func reset() {
        lock.lock()
        claimed = false
        lock.unlock()
    }
}

// MARK: - Value types

/// Opaque built-and-signed transaction handle.
struct PreparedSend: Equatable {
    /// Serialized signed tx bytes — become `Payment.transactions[0]` and feed the L6 `DSTransaction` shim.
    let txData: Data
    /// Exact fee in duffs, settled by the SDK's coin selection when the tx was built.
    let fee: UInt64
    /// 32-byte txid in **display order** (double-SHA256, byte-reversed). Logging / callback only.
    let txHashDisplay: Data
    /// Opaque SDK transaction handle (the built `FinalizedCoreTransaction` and its signer),
    /// carried so the L6 adapter can broadcast the exact built tx. Kept as `AnyObject` so this module stays
    /// Foundation-only. nil in test fakes. Excluded from equality.
    let sdkTransaction: AnyObject?

    init(txData: Data, fee: UInt64, txHashDisplay: Data, sdkTransaction: AnyObject? = nil) {
        self.txData = txData
        self.fee = fee
        self.txHashDisplay = txHashDisplay
        self.sdkTransaction = sdkTransaction
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.txData == rhs.txData && lhs.fee == rhs.fee && lhs.txHashDisplay == rhs.txHashDisplay
    }
}

/// The fully-prepared, ready-to-send result of `prepareForConfirmation`. Carries no
/// `PreparedSend` — nothing is built yet (spend-safety invariant).
struct Confirmation {
    let merchantName: String?
    /// true only for a trusted x509 request; false for `pki_type == "none"`.
    let isSecure: Bool
    /// Resolved outputs in request order (multi-recipient merchants supported).
    let recipients: [(address: String, amount: UInt64)]
    /// Σ recipient amounts (what the merchant receives).
    let amount: UInt64
    /// The network fee the user approves: the preview estimate, or the built fee once a build
    /// cost more (`confirmingFee`). `confirmAndSend` refuses a build above it before anything
    /// is posted or broadcast.
    let estimatedFee: UInt64
    var estimatedTotal: UInt64 { amount + estimatedFee } // fee charged ON TOP
    let network: PaymentNetwork
    /// POST target for the Payment. nil ⇒ no merchant round-trip (plain address-style request).
    let paymentURL: URL?
    /// "dash"/"bitcoin" — drives the L3 content-type headers.
    let scheme: String
    /// Echoed verbatim into `Payment.merchantData` (BIP70 round-trips it).
    let merchantData: Data?
    /// Merchant memo from `PaymentDetails` (UI subtitle).
    let memo: String?
    /// From `?sender=` — the scheme L6 opens for the x-callback-url after a good send.
    let callbackScheme: String?
    /// The original request, for the send-time expiry re-check and audit.
    let request: PaymentRequest
    /// The wallet and network active when the request was prepared (`WalletSending`'s opaque
    /// token). The send builds only while they are still active, so a switch while the
    /// confirmation or the PIN prompt is up is refused.
    let signingContext: AnyObject
    /// Single-use claim so the same prepared confirmation can't be sent twice (see `confirmAndSend`).
    /// Default-initialized: a reference shared by every value copy of this `Confirmation`
    /// and by its fee revisions (`confirmingFee`).
    var sendGuard = BIP70SendGuard()

    var primaryAddress: String? { recipients.first?.address }

    /// This confirmation with `fee` as the approved network fee. It keeps the same send claim,
    /// so once either version has sent, neither can send again.
    func confirmingFee(_ fee: UInt64) throws -> Confirmation {
        guard !amount.addingReportingOverflow(fee).overflow else { throw BIP70Error.malformedRequest }
        return Confirmation(merchantName: merchantName, isSecure: isSecure, recipients: recipients, amount: amount,
                            estimatedFee: fee, network: network, paymentURL: paymentURL, scheme: scheme,
                            merchantData: merchantData, memo: memo, callbackScheme: callbackScheme, request: request,
                            signingContext: signingContext, sendGuard: sendGuard)
    }
}

/// Outcome of a completed send: the tx was broadcast; the merchant round-trip was attempted.
struct SendResult {
    /// Display-order txid hex — logging / UI / callback only (NOT the CTX authoritative txid).
    let txidHexDisplay: String
    /// Display-order txid bytes (the same value as `txidHexDisplay`, binary) —
    /// L6 reverses these to wire order for the recent-sends registry key.
    let txHashDisplay: Data
    /// The actual built fee in duffs.
    let fee: UInt64
    /// Σ recipient amounts (duffs) — what the merchant receives, fee excluded.
    let amount: UInt64
    /// First recipient address, for the send-success screen's "Sent to" line.
    let primaryAddress: String?
    /// Merchant ACK memo, if any. nil when there was no POST or the POST/ACK soft-failed.
    let ackMemo: String?
    /// Ready-to-open x-callback-url, or nil. L6 performs `UIApplication.open`.
    let callbackURL: URL?
}

// MARK: - Service

final class BIP70PaymentService {

    private let transport: PaymentProtocolTransporting
    private let verifier: PaymentRequestVerifier
    private let wallet: WalletSending
    private let receiveAddress: ReceiveAddressProviding
    private let auth: SendAuthorizing
    /// When true, allow unsigned (`pki_type == "none"`) requests. Invalid SIGNED requests are
    /// always blocked regardless of this flag.
    private let allowUntrustedUnsigned: Bool

    init(transport: PaymentProtocolTransporting = PaymentProtocolTransport(requiresHTTPS: false),
         verifier: PaymentRequestVerifier = PaymentRequestVerifier(),
         wallet: WalletSending,
         receiveAddress: ReceiveAddressProviding,
         auth: SendAuthorizing,
         allowUntrustedUnsigned: Bool = true) {
        self.transport = transport
        self.verifier = verifier
        self.wallet = wallet
        self.receiveAddress = receiveAddress
        self.auth = auth
        self.allowUntrustedUnsigned = allowUntrustedUnsigned
    }

    // MARK: Prepare (no build, no spend)

    /// Fetch → verify → policy → network-match → expiry → resolve outputs. Builds nothing and
    /// spends nothing; the returned `Confirmation` is what the confirm UI / headless path acts on.
    func prepareForConfirmation(from requestURL: URL,
                                scheme: String,
                                network: PaymentNetwork,
                                callbackScheme: String? = nil,
                                now: Date = Date()) async throws -> Confirmation {

        // The wallet and network `network` was resolved for; the send is refused once they
        // change. With none bound there is nothing to send from: refused before the fetch,
        // rather than showing a confirmation that cannot be sent.
        guard let signingContext = await wallet.captureSigningContext() else {
            throw BIP70Error.walletNotReady
        }

        // 1. Fetch (L3).
        let request = try await transport.fetchRequest(from: requestURL, scheme: scheme)

        // 2. Verify (L2): X.509 chain + signature + (when valid) expiry.
        let verdict = verifier.verify(request, now: now)

        // 3. Untrusted-cert policy.
        if request.pkiType != "none" {
            // Signed: must be valid. Always blocked otherwise, regardless of the flag.
            if let error = Self.verificationError(for: verdict) { throw error }
        } else {
            // Unsigned: allowed iff the flag permits. Expiry still applies.
            guard allowUntrustedUnsigned else {
                throw BIP70Error.unsignedRequest
            }
            if let error = Self.verificationError(for: verdict) { throw error }
        }

        let details = request.details

        // 4. Network match. nil ⇒ no check (use active network); recognized ⇒ must equal it;
        //    present-but-unrecognized ⇒ mismatch.
        if let netString = details.network {
            if let requested = Self.paymentNetwork(fromString: netString) {
                guard requested == network else {
                    throw BIP70Error.networkMismatch(requested: netString)
                }
            } else {
                throw BIP70Error.networkMismatch(requested: netString)
            }
        }

        // 5. Expiry re-check (cheap defense-in-depth so prepare never returns an expired
        //    Confirmation). The authoritative re-check is at send time in confirmAndSend, since
        //    the user may linger on the confirm screen between prepare and send.
        try Self.assertNotExpired(details.expires, now: now)

        // 6. Resolve outputs (L4): scriptPubKey → address. Throws .nonStandardScript /
        //    .malformedRequest. Order preserved, all-or-nothing.
        let recipients = try ScriptAddressCodec.resolveOutputs(details.outputs, network: network)
        guard !recipients.isEmpty else { throw BIP70Error.malformedRequest }

        // A request whose outputs do not sum within UInt64 is malformed, not a crash.
        var amount: UInt64 = 0
        for recipient in recipients {
            let (sum, overflowed) = amount.addingReportingOverflow(recipient.amount)
            guard !overflowed else { throw BIP70Error.malformedRequest }
            amount = sum
        }
        // The fee is charged on top, so the total must fit too.
        let estimatedFee = Self.estimatedFee(recipientCount: recipients.count)
        guard !amount.addingReportingOverflow(estimatedFee).overflow else { throw BIP70Error.malformedRequest }
        return Confirmation(
            merchantName: verdict.commonName,
            isSecure: verdict.isSecure,
            recipients: recipients,
            amount: amount,
            estimatedFee: estimatedFee,
            network: network,
            paymentURL: details.paymentURL.flatMap { URL(string: $0) },
            scheme: scheme,
            merchantData: details.merchantData,
            memo: details.memo,
            callbackScheme: callbackScheme,
            request: request,
            signingContext: signingContext)
    }

    // MARK: Send (the only spend point)

    /// Build/sign → (if a payment_url) POST the Payment + read the ACK → broadcast. BIP70-correct
    /// ordering: the merchant sees the signed transaction and acknowledges it BEFORE any coins
    /// move, so a rejecting or unreachable merchant stops the spend with the money unspent.
    ///
    /// Send-guard invariant: the guard resets (retry allowed) only while nothing has been
    /// broadcast — build/sign failures, POST/ACK failures, and a broadcast refused before it was
    /// submitted with no merchant holding the bytes. Once a broadcast is submitted, or the
    /// merchant acknowledged the bytes, the guard is never reset: the merchant holds the signed bytes and may broadcast them
    /// independently, so a retry would rebuild a conflicting spend of the same inputs.
    /// - Parameter awaitAcceptance: `true` (the default) blocks until the SDK returns a
    ///   network-acceptance verdict, so the caller can report a rejection. `false` returns as
    ///   soon as the merchant has acknowledged the Payment and the broadcast has been handed
    ///   to the SDK, leaving the verdict to resolve in the background — for flows (gift cards)
    ///   where the merchant fulfils the order from its own copy of the signed bytes and the
    ///   verdict changes nothing the user is waiting for.
    func confirmAndSend(_ confirmation: Confirmation,
                        now: Date = Date(),
                        awaitAcceptance: Bool = true) async throws -> SendResult {

        // 1. Expiry re-check at send time (the user may have lingered on the confirm screen).
        try Self.assertNotExpired(confirmation.request.details.expires, now: now)

        // 2. A signed merchant request with nowhere to POST is invalid.
        try Self.assertSignedRequestHasPaymentURL(confirmation)

        // 3. Claim the single-use send slot AFTER the pre-spend checks (so an expired/no-URL
        //    request stays freely retryable). A concurrent double-tap or a re-tap after a
        //    successful spend — both share this confirmation's guard — is rejected with .alreadySent.
        try confirmation.sendGuard.begin()

        // 4. Build + sign only — nothing is broadcast yet, so any throw releases the claim.
        let prepared: PreparedSend
        do {
            let sdkRecipients = confirmation.recipients.map { (address: $0.address, amountDuffs: $0.amount) }
            prepared = try await wallet.buildSignedTransaction(
                recipients: sdkRecipients, signingContext: confirmation.signingContext)
        } catch {
            confirmation.sendGuard.reset()
            throw error
        }

        // The preview priced one input; a build spending more can cost more than the user
        // approved. Refuse it before the merchant or the network sees it. Dropping `prepared`
        // abandons the build and releases its inputs.
        guard prepared.fee <= confirmation.estimatedFee else {
            confirmation.sendGuard.reset()
            logger.info("BIP70: built fee \(prepared.fee, privacy: .private) above the approved \(confirmation.estimatedFee, privacy: .private); refused before sending")
            throw BIP70Error.feeAboveConfirmed(builtFee: prepared.fee)
        }

        // The merchant receives the signed bytes with the Payment and can broadcast them, so a
        // wallet or network switch since the build is refused here, while nothing has left
        // the device. The broadcast checks again for a switch during the POST.
        do {
            try await wallet.ensureSendable(prepared)
        } catch {
            confirmation.sendGuard.reset()
            throw error
        }

        // 5. Merchant round-trip BEFORE broadcast, if there's a payment_url. A decoded ACK is
        //    the acknowledgement (BIP70 has no reject bit — rejection surfaces as an HTTP or
        //    decode failure). A failure here is a hard throw with the money unspent; the guard
        //    resets so the user can retry. Caveat (accepted): a POST that fails after the
        //    merchant received the bytes leaves them able to broadcast independently while a
        //    retry rebuilds a conflicting tx.
        var ackMemo: String?
        if let url = confirmation.paymentURL {
            let refundTo = makeRefundOutputs(amount: confirmation.amount, network: confirmation.network)
            let payment = Payment(merchantData: confirmation.merchantData,
                                  transactions: [prepared.txData],
                                  refundTo: refundTo,
                                  memo: nil)
            do {
                let ack = try await transport.postPayment(payment, to: url, scheme: confirmation.scheme)
                ackMemo = ack.memo
            } catch {
                confirmation.sendGuard.reset()
                // Carry the tx hash out with the failure. The caveat above is not hypothetical:
                // losing the network between the POST and its response leaves the merchant
                // holding the signed bytes, fulfilling the order and broadcasting them, while
                // the caller has nothing to record the purchase against.
                throw BIP70Error.paymentNotAcknowledged(
                    txHashDisplay: prepared.txHashDisplay,
                    reason: AppLogMessage.errorSummary(error))
            }
        }

        // 6. Broadcast. From this point the guard is reset only for a broadcast refused before
        // it was submitted with no merchant holding the bytes — see the invariant above.
        // Skipping the verdict is only defensible because the merchant's acknowledgement already
        // committed the spend. An unsigned request without a `payment_url` never posts a Payment,
        // so nothing has committed anything and the broadcast outcome is the only signal there is.
        // Reaching here with a payment URL means the ACK decoded — a failure would have thrown.
        let acknowledged = confirmation.paymentURL != nil

        let txidHexDisplay: String
        if awaitAcceptance || !acknowledged {
            do {
                txidHexDisplay = try await wallet.broadcast(prepared)
            } catch BIP70Error.walletChanged where !acknowledged {
                // Refused before it was submitted, and no merchant holds the bytes: nothing was
                // sent, so the same confirmation may be sent again.
                confirmation.sendGuard.reset()
                throw BIP70Error.walletChanged
            } catch BIP70Error.walletChanged {
                throw Self.walletChangedAfterAcknowledgement(prepared)
            }
        } else {
            // The merchant already acknowledged the signed bytes, so the spend is committed
            // whatever the network verdict turns out to be. Hand the broadcast off and report
            // the app-computed txid now: the caller records the purchase against it and the
            // verdict only decides what gets logged here.
            //
            // A switch during the POST would make that broadcast refuse, and its refusal would
            // reach only the log, so it is caught here and reported as above. A switch after this
            // check and before the handed-off broadcast runs is not reported to the caller: the
            // broadcast refuses and logs it, and the merchant holds the bytes either way.
            do {
                try await wallet.ensureSendable(prepared)
            } catch BIP70Error.walletChanged {
                throw Self.walletChangedAfterAcknowledgement(prepared)
            }
            txidHexDisplay = prepared.txHashDisplay.map { String(format: "%02x", $0) }.joined()
            let wallet = self.wallet
            Task.detached(priority: .userInitiated) {
                do {
                    _ = try await wallet.broadcast(prepared)
                } catch BIP70Error.walletChanged {
                    logger.error(
                        "BIP70: background broadcast of \(txidHexDisplay, privacy: .public) refused: the active wallet or network changed after the merchant's acknowledgement")
                } catch {
                    logger.error(
                        "BIP70: background broadcast of \(txidHexDisplay, privacy: .public) ended without acceptance: \(error)")
                }
            }
        }

        let callbackURL = Self.makeCallbackURL(scheme: confirmation.callbackScheme,
                                               address: confirmation.primaryAddress,
                                               txidHexDisplay: txidHexDisplay)
        return SendResult(txidHexDisplay: txidHexDisplay,
                          txHashDisplay: prepared.txHashDisplay,
                          fee: prepared.fee,
                          amount: confirmation.amount,
                          primaryAddress: confirmation.primaryAddress,
                          ackMemo: ackMemo,
                          callbackURL: callbackURL)
    }

    /// One-shot entry for headless flows (CTX gift cards): prepare, let the caller check the
    /// prepared request, authorize, then send.
    ///
    /// The request is fetched and verified BEFORE the PIN/biometric prompt, so the user
    /// authorizes a request the caller has already accepted. A throw from `validate` ends the
    /// flow with no prompt shown and nothing built.
    /// - Parameter validate: the caller's own acceptance check on the prepared request (for
    ///   example, that `Confirmation.amount` matches what the user approved). It may suspend
    ///   to ask the user. This layer holds no such policy; it only runs the hook.
    /// - Parameter now: the clock. It is read before the fetch, once the request is prepared,
    ///   once `validate` returns, and after the prompt: a request that expires while it is
    ///   fetched or while `validate` waits gets no prompt, and one that expires while the
    ///   prompt is open is not sent.
    func confirmAndSendHeadless(from requestURL: URL,
                                scheme: String,
                                network: PaymentNetwork,
                                callbackScheme: String? = nil,
                                now: () -> Date = { Date() },
                                awaitAcceptance: Bool = true,
                                validate: ((Confirmation) async throws -> Void)? = nil) async throws -> SendResult {
        let confirmation = try await prepareForConfirmation(from: requestURL, scheme: scheme,
                                                            network: network, callbackScheme: callbackScheme, now: now())
        return try await authorizeAndSend(confirmation, now: now, awaitAcceptance: awaitAcceptance, validate: validate)
    }

    /// The headless flow from a prepared request on: the checks that need no prompt, the
    /// caller's `validate`, the PIN/biometric prompt, then the send.
    ///
    /// A signed request with no payment URL is refused here, before `validate` and before the
    /// prompt, so the user is asked nothing about a request that `confirmAndSend` would refuse.
    ///
    /// The prompt covers the amount and the network fee. A build that costs more fee than
    /// approved is put to `validate` and the prompt once more with the built fee, then built
    /// again; a second rise is refused.
    func authorizeAndSend(_ confirmation: Confirmation,
                          now: () -> Date = { Date() },
                          awaitAcceptance: Bool = true,
                          validate: ((Confirmation) async throws -> Void)? = nil) async throws -> SendResult {
        try Self.assertNotExpired(confirmation.request.details.expires, now: now())
        try Self.assertSignedRequestHasPaymentURL(confirmation)
        do {
            return try await approveAndSend(confirmation, now: now, awaitAcceptance: awaitAcceptance, validate: validate)
        } catch BIP70Error.feeAboveConfirmed(let builtFee) {
            return try await approveAndSend(try confirmation.confirmingFee(builtFee), now: now,
                                            awaitAcceptance: awaitAcceptance, validate: validate)
        }
    }

    private func approveAndSend(_ confirmation: Confirmation,
                                now: () -> Date,
                                awaitAcceptance: Bool,
                                validate: ((Confirmation) async throws -> Void)?) async throws -> SendResult {
        if let validate {
            try await validate(confirmation)
            try Self.assertNotExpired(confirmation.request.details.expires, now: now())
        }
        try await auth.authorize(spendAmount: confirmation.estimatedTotal)
        return try await confirmAndSend(confirmation, now: now(), awaitAcceptance: awaitAcceptance)
    }

    // MARK: Helpers

    /// The wallet or network switched during the POST. The app does not broadcast, but the
    /// merchant acknowledged the signed bytes and can broadcast them, so this is not "nothing
    /// was sent": it is reported as a spend whose outcome is unknown.
    private static func walletChangedAfterAcknowledgement(_ prepared: PreparedSend) -> BIP70Error {
        logger.info("BIP70: wallet or network changed after the merchant's acknowledgement; not broadcast")
        return .broadcastOutcomeUnknown(
            txHashDisplay: prepared.txHashDisplay,
            reason: "the active wallet or network changed after the merchant received the payment")
    }

    /// `Payment.refund_to` = our own receive address as a single P2PKH output for the full amount.
    /// A nil/undecodable receive address yields an empty refund_to (valid BIP70), not a failure.
    private func makeRefundOutputs(amount: UInt64, network: PaymentNetwork) -> [PaymentOutput] {
        guard let mine = receiveAddress.receiveAddress(),
              let script = ScriptAddressCodec.scriptPubKey(forAddress: mine, network: network) else {
            return []
        }
        return [PaymentOutput(amount: amount, script: script)]
    }

    /// The error a failed verdict is refused with: its certificate failure, or `.expired` when
    /// the request expired; `nil` when the verdict is valid. A failed verdict with neither
    /// reason is a verifier bug, refused as an untrusted chain.
    static func verificationError(for verdict: PaymentRequestVerifier.Verdict) -> BIP70Error? {
        guard !verdict.isValid else { return nil }
        if let failure = verdict.certificateFailure { return .untrustedCertificate(failure) }
        if verdict.isExpired { return .expired }
        assertionFailure("Failed BIP70 verdict without a reason")
        return .untrustedCertificate(.untrustedChain)
    }

    private static func assertSignedRequestHasPaymentURL(_ confirmation: Confirmation) throws {
        if confirmation.isSecure, confirmation.paymentURL == nil {
            throw BIP70Error.missingPaymentURL
        }
    }

    private static func assertNotExpired(_ expires: UInt64, now: Date) throws {
        if expires >= 1, now.timeIntervalSince1970 > Double(expires) {
            throw BIP70Error.expired
        }
    }

    /// Maps a BIP70 `details.network` string to a `PaymentNetwork`. nil ⇒ unknown/absent.
    /// Reproduces DashSync's `chainForNetworkName:` value set.
    ///
    /// No string names a devnet: BIP70 has no devnet token. A request carrying
    /// `"test"` therefore resolves to `.testnet`, and a wallet running on a
    /// devnet fails the equality check above with `.networkMismatch` — the
    /// intended outcome, not a gap. The two share address version bytes, so
    /// nothing downstream would catch the mismatch on its own.
    static func paymentNetwork(fromString string: String?) -> PaymentNetwork? {
        switch string?.lowercased() {
        case "main", "live", "livenet", "mainnet": return .mainnet
        case "test", "testnet": return .testnet
        default: return nil
        }
    }

    /// Preview-grade fee estimate: version/locktime overhead + one input + one output per
    /// recipient + a change output, at the SDK's Core fee rate. The authoritative fee is the
    /// built one.
    static func estimatedFee(recipientCount: Int) -> UInt64 {
        let overhead = 10, perInput = 148, perOutput = 34
        return SwiftDashSDKTransactionSender.fee(
            forBytes: UInt64(overhead + perInput + perOutput * (recipientCount + 1)))
    }

    /// Builds the x-callback-url string L6 opens after a good send. Matches the legacy
    /// `DWPaymentProcessor` format. nil unless both a callback scheme and a primary address exist.
    static func makeCallbackURL(scheme: String?, address: String?, txidHexDisplay: String) -> URL? {
        CallbackScheme.payAckURL(scheme: scheme, address: address, txid: txidHexDisplay)
    }
}
