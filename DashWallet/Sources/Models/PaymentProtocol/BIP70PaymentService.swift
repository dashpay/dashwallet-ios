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
    /// Build + sign a multi-recipient tx. Does NOT broadcast — the returned `PreparedSend`
    /// carries the built transaction handle for a later `broadcast(_:)`.
    func buildSignedTransaction(recipients: [(address: String, amountDuffs: UInt64)]) async throws -> PreparedSend
    /// Broadcast a previously-prepared tx; returns the display-order txid hex.
    func broadcast(_ prepared: PreparedSend) async throws -> String
    /// Throws if the wallet or network that signed `prepared` is no longer the active one: before the merchant or the
    /// network sees the bytes, and before the PIN is asked for them.
    func refuseIfSignerChanged(_ prepared: PreparedSend) throws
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

    /// Whether a send holds the claim, or spent it: the request cannot be built again while it does.
    var isClaimed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return claimed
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
    /// Opaque SDK transaction handle (the built `FinalizedCoreTransaction`), carried so the
    /// L6 adapter can broadcast the exact built tx. Kept as `AnyObject` so this module stays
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
                            sendGuard: sendGuard)
    }
}

/// A signed transaction for a `Confirmation`, not yet POSTed or broadcast. It carries the confirmation's
/// single-use claim from `buildForSend` to `postAndBroadcast`.
struct BuiltSend {
    let confirmation: Confirmation
    let prepared: PreparedSend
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
    /// The time `postAndBroadcast` re-checks expiry against once the merchant acknowledged the Payment.
    private let clock: () -> Date

    init(transport: PaymentProtocolTransporting = PaymentProtocolTransport(requiresHTTPS: false),
         verifier: PaymentRequestVerifier = PaymentRequestVerifier(),
         wallet: WalletSending,
         receiveAddress: ReceiveAddressProviding,
         auth: SendAuthorizing,
         allowUntrustedUnsigned: Bool = true,
         clock: @escaping () -> Date = Date.init) {
        self.transport = transport
        self.verifier = verifier
        self.wallet = wallet
        self.receiveAddress = receiveAddress
        self.auth = auth
        self.allowUntrustedUnsigned = allowUntrustedUnsigned
        self.clock = clock
    }

    // MARK: Prepare (no build, no spend)

    /// Fetch → verify → policy → network-match → expiry → resolve outputs. Builds nothing and
    /// spends nothing; the returned `Confirmation` is what the confirm UI / headless path acts on.
    func prepareForConfirmation(from requestURL: URL,
                                scheme: String,
                                network: PaymentNetwork,
                                callbackScheme: String? = nil,
                                now: Date = Date()) async throws -> Confirmation {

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

        // A merchant-controlled total: checked, and within the coin supply.
        var amount: UInt64 = 0
        for recipient in recipients {
            let (sum, overflow) = amount.addingReportingOverflow(recipient.amount)
            guard !overflow, sum <= kMaxDashSupplyDuffs else { throw BIP70Error.malformedRequest }
            amount = sum
        }
        // A payment_url the wallet can't post to is refused, not taken for none: without it the
        // send would skip the merchant's acknowledgement.
        var paymentURL: URL?
        if let raw = details.paymentURL {
            // Taken as written: a URL Foundation had to repair is not the merchant's endpoint.
            guard let url = URL(string: raw), url.absoluteString == raw, url.host?.isEmpty == false,
                  ["http", "https"].contains(url.scheme?.lowercased()) else {
                throw BIP70Error.malformedRequest
            }
            paymentURL = url
        }
        // The fee is charged on top, so the total must fit too.
        let estimatedFee = Self.estimatedFee(recipientCount: recipients.count)
        guard !amount.addingReportingOverflow(estimatedFee).overflow else { throw BIP70Error.malformedRequest }
        DWLogger.log("BIP70: request fetched — signed: \(request.pkiType != "none"), outputs: \(recipients.count), "
            + "expires: \(Self.expiryDescription(details.expires, now: now)), "
            + "payment URL: \(details.paymentURL != nil)")
        return Confirmation(
            merchantName: verdict.commonName,
            isSecure: verdict.isSecure,
            recipients: recipients,
            amount: amount,
            estimatedFee: estimatedFee,
            network: network,
            paymentURL: paymentURL,
            scheme: scheme,
            merchantData: details.merchantData,
            memo: details.memo,
            callbackScheme: callbackScheme,
            request: request)
    }

    // MARK: Send (the only spend point)

    /// Build/sign → (if a payment_url) POST the Payment + read the ACK → broadcast. BIP70-correct
    /// ordering: the merchant sees the signed transaction and acknowledges it BEFORE any coins
    /// move, so a rejecting or unreachable merchant stops the spend with the money unspent.
    ///
    /// Send-guard invariant: the guard resets (retry allowed) only while nothing has been
    /// broadcast — build/sign failures and POST/ACK failures. Once broadcast is attempted the
    /// guard is never reset: the merchant holds the signed bytes and may broadcast them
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
        let built = try await buildForSend(confirmation, now: now)
        return try await postAndBroadcast(built, now: now, awaitAcceptance: awaitAcceptance)
    }

    /// The first half of the send: the pre-spend checks, the single-use claim and build + sign. Nothing is
    /// POSTed or broadcast, so a throw releases the claim and the caller can retry. The returned `BuiltSend`
    /// holds the claim until `postAndBroadcast` consumes it.
    func buildForSend(_ confirmation: Confirmation, now: Date = Date()) async throws -> BuiltSend {

        // 1. Expiry re-check at send time (the user may have lingered on the confirm screen).
        DWLogger.log("BIP70: sending — request expires: \(Self.expiryDescription(confirmation.request.details.expires, now: now))")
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
            prepared = try await wallet.buildSignedTransaction(recipients: sdkRecipients)
        } catch {
            confirmation.sendGuard.reset()
            throw error
        }
        return BuiltSend(confirmation: confirmation, prepared: prepared)
    }

    /// Throws if the wallet or network that signed `built` is no longer the active one.
    func refuseIfSignerChanged(_ built: BuiltSend) throws {
        try wallet.refuseIfSignerChanged(built.prepared)
    }

    /// Throws `expired` if `built`'s request expired by `clock`: Confirm's Send checks it before its prompt.
    func refuseIfExpired(_ built: BuiltSend) throws {
        try Self.assertNotExpired(built.confirmation.request.details.expires, now: clock())
    }

    /// The second half of the send: POST the Payment, then broadcast. Spends the claim `buildForSend` took.
    /// Re-checks expiry first: Confirm builds when it opens and this runs at the tap, so the request may have
    /// expired in between. An expired request releases the claim with nothing POSTed or broadcast. Checks it again
    /// by `clock` once the merchant acknowledged the Payment: a request that expired during the POST is not
    /// broadcast, and as the merchant holds the signed bytes it throws `failedAfterAcknowledgement`.
    func postAndBroadcast(_ built: BuiltSend, now: Date = Date(),
                          awaitAcceptance: Bool = true) async throws -> SendResult {
        let confirmation = built.confirmation
        let prepared = built.prepared

        do {
            try Self.assertNotExpired(confirmation.request.details.expires, now: now)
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

        // The signing wallet and network are still the active ones, before the merchant sees the bytes: the merchant
        // can broadcast them, so a refusal at the broadcast would come too late.
        do {
            try wallet.refuseIfSignerChanged(prepared)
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
            let posted = Date()
            do {
                let ack = try await transport.postPayment(payment, to: url, scheme: confirmation.scheme)
                ackMemo = ack.memo
                DWLogger.log("BIP70: payment \(prepared.txHashDisplay.map { String(format: "%02x", $0) }.joined()) "
                    + "(fee \(prepared.fee) duffs) acknowledged in \(Self.milliseconds(since: posted)) ms, "
                    + "memo: \(ack.memo?.isEmpty == false)")
            } catch {
                DWLogger.log("BIP70: payment not acknowledged after \(Self.milliseconds(since: posted)) ms: "
                    + AppLogMessage.errorSummary(error))
                confirmation.sendGuard.reset()
                // Carry the tx hash out with the failure. The caveat above is not hypothetical:
                // losing the network between the POST and its response leaves the merchant
                // holding the signed bytes, fulfilling the order and broadcasting them, while
                // the caller has nothing to record the purchase against.
                throw BIP70Error.paymentNotAcknowledged(
                    txHashDisplay: prepared.txHashDisplay,
                    reason: AppLogMessage.errorSummary(error))
            }
            do {
                try Self.assertNotExpired(confirmation.request.details.expires, now: clock())
            } catch {
                throw BIP70Error.failedAfterAcknowledgement(
                    txHashDisplay: prepared.txHashDisplay, reason: error.localizedDescription)
            }
        }

        // 6. Broadcast. From this point the guard is never reset — see the invariant above.
        // Skipping the verdict is only defensible because the merchant's acknowledgement already
        // committed the spend. An unsigned request without a `payment_url` never posts a Payment,
        // so nothing has committed anything and the broadcast outcome is the only signal there is.
        // Reaching here with a payment URL means the ACK decoded — a failure would have thrown.
        let acknowledged = confirmation.paymentURL != nil

        let txidHexDisplay: String
        if awaitAcceptance || !acknowledged {
            do {
                txidHexDisplay = try await wallet.broadcast(prepared)
            } catch let error as BIP70Error {
                throw error
            } catch {
                // After the merchant's ACK any broadcast error leaves the spend committed, so type it
                // as such instead of letting the underlying error's own kind decide the outcome.
                guard acknowledged else { throw error }
                throw BIP70Error.failedAfterAcknowledgement(
                    txHashDisplay: prepared.txHashDisplay, reason: error.localizedDescription)
            }
        } else {
            // The merchant already acknowledged the signed bytes, so the spend is committed
            // whatever the network verdict turns out to be. Hand the broadcast off and report
            // the app-computed txid now: the caller records the purchase against it and the
            // verdict only decides what gets logged here.
            txidHexDisplay = prepared.txHashDisplay.map { String(format: "%02x", $0) }.joined()
            let wallet = self.wallet
            Task.detached(priority: .userInitiated) {
                do {
                    _ = try await wallet.broadcast(prepared)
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
                                validate: ((Confirmation) async throws -> Void)? = nil,
                                holdingSend: SendHolding = { try await $0() }) async throws -> SendResult {
        let confirmation = try await prepareForConfirmation(from: requestURL, scheme: scheme,
                                                            network: network, callbackScheme: callbackScheme, now: now())
        return try await authorizeAndSend(confirmation, now: now, awaitAcceptance: awaitAcceptance, validate: validate,
                                          holdingSend: holdingSend)
    }

    /// Wraps the send itself — build, acknowledgement and broadcast — after `validate` and the
    /// prompt, so a caller can hold app state (the app's one send in flight) for exactly that.
    typealias SendHolding = (() async throws -> SendResult) async throws -> SendResult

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
                          validate: ((Confirmation) async throws -> Void)? = nil,
                          holdingSend: SendHolding = { try await $0() }) async throws -> SendResult {
        try Self.assertNotExpired(confirmation.request.details.expires, now: now())
        try Self.assertSignedRequestHasPaymentURL(confirmation)
        do {
            return try await approveAndSend(confirmation, now: now, awaitAcceptance: awaitAcceptance, validate: validate,
                                            holdingSend: holdingSend)
        } catch BIP70Error.feeAboveConfirmed(let builtFee) {
            return try await approveAndSend(try confirmation.confirmingFee(builtFee), now: now,
                                            awaitAcceptance: awaitAcceptance, validate: validate, holdingSend: holdingSend)
        }
    }

    private func approveAndSend(_ confirmation: Confirmation,
                                now: () -> Date,
                                awaitAcceptance: Bool,
                                validate: ((Confirmation) async throws -> Void)?,
                                holdingSend: SendHolding) async throws -> SendResult {
        if let validate {
            try await validate(confirmation)
            try Self.assertNotExpired(confirmation.request.details.expires, now: now())
        }
        try await auth.authorize(spendAmount: confirmation.estimatedTotal)
        let sentAt = now()
        return try await holdingSend { try await self.confirmAndSend(confirmation, now: sentAt, awaitAcceptance: awaitAcceptance) }
    }

    // MARK: Helpers

    /// How long a request has left, for the log: "never", "expired 12 s ago" or "in 840 s".
    /// Any `expires` the merchant sends is printable: the arithmetic is in Double, so no value traps.
    static func expiryDescription(_ expires: UInt64, now: Date) -> String {
        guard expires > 0 else { return "never" }
        let left = Double(expires) - now.timeIntervalSince1970
        return left < 0
            ? "expired \(String(format: "%.0f", -left)) s ago"
            : "in \(String(format: "%.0f", left)) s"
    }

    private static func milliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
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
    /// No string names a devnet or regtest: BIP70 has no token for them. A request carrying
    /// `"test"` therefore resolves to `.testnet`, and a wallet running on
    /// one of those fails the equality check above with `.networkMismatch` — the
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
