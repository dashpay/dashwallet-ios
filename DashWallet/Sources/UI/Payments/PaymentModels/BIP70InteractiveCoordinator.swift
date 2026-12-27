//
//  BIP70InteractiveCoordinator.swift
//  DashWallet
//
//  BIP70 Layer 6 — the @objc bridge between the ObjC `DWPaymentProcessor` (interactive QR /
//  deep-link / clipboard flow) and the pure-Swift `BIP70PaymentService`. ObjC can't `await`, so
//  the surface is completion-based; the opaque boxes carry the Swift `Confirmation`/`SendResult`
//  across the language boundary without exposing their (tuple-bearing) shapes to ObjC.
//

import Foundation

/// Opaque carrier for a prepared `Confirmation` handed to / from ObjC. ObjC reads the @objc
/// accessors to build the confirm-screen `DWPaymentOutput`; it hands the same box back to
/// `confirmAndSend`.
@objc(DWBIP70ConfirmationBox)
final class BIP70ConfirmationBox: NSObject {
    let confirmation: Confirmation
    /// Why the confirm screen is shown again, for a confirmation repriced after a refused send.
    let notice: String?
    init(_ confirmation: Confirmation, notice: String? = nil) {
        self.confirmation = confirmation
        self.notice = notice
    }

    @objc var merchantName: String? { confirmation.merchantName }
    @objc var isSecure: Bool { confirmation.isSecure }
    @objc var amount: UInt64 { confirmation.amount }
    @objc var estimatedFee: UInt64 { confirmation.estimatedFee }
    @objc var primaryAddress: String? { confirmation.primaryAddress }
    @objc var memo: String? { confirmation.memo }
    /// How many different addresses the request pays. The confirm screen shows one address.
    @objc var recipientCount: Int { BIP70InteractivePolicy.addressCount(of: confirmation) }
    /// One line per different address, in the request's order: the amount it receives (outputs
    /// to the same address added up), then the address. The amount comes first so a wrapped
    /// line breaks before the address, not inside the pair. The confirm screen lists these for an
    /// unsigned request that pays more than one address.
    @objc var recipientLines: [String] {
        BIP70InteractivePolicy.subtotals(of: confirmation).map {
            "\($0.amount.formattedDashAmountWithoutCurrencySymbol) DASH: \($0.address)"
        }
    }
    /// The request's name as every confirm screen shows it (`BIP70InteractivePolicy.recipientName`).
    var recipientName: String? {
        BIP70InteractivePolicy.recipientName(merchantName: confirmation.merchantName, isSecure: confirmation.isSecure)
    }
    /// The request's note as every confirm screen shows it (`BIP70InteractivePolicy.note`).
    var note: String? { BIP70InteractivePolicy.note(memo: confirmation.memo, isSecure: confirmation.isSecure) }
    /// The request's addresses as every confirm screen states them (`BIP70InteractivePolicy.recipientsNotice`).
    var recipientsNotice: String? {
        BIP70InteractivePolicy.recipientsNotice(of: confirmation, isSecure: confirmation.isSecure)
    }

    /// `BIP70InteractivePolicy.recipientName`, bridged to Objective-C.
    @objc(recipientNameForMerchantName:isSecure:)
    static func recipientName(merchantName: String?, isSecure: Bool) -> String? {
        BIP70InteractivePolicy.recipientName(merchantName: merchantName, isSecure: isSecure)
    }

    /// `BIP70InteractivePolicy.note`, bridged to Objective-C.
    @objc(noteForMemo:isSecure:)
    static func note(memo: String?, isSecure: Bool) -> String? {
        BIP70InteractivePolicy.note(memo: memo, isSecure: isSecure)
    }

    /// `BIP70InteractivePolicy.recipientsNotice`, bridged to Objective-C.
    @objc(recipientsNoticeIsSecure:)
    func recipientsNotice(isSecure: Bool) -> String? {
        BIP70InteractivePolicy.recipientsNotice(of: confirmation, isSecure: isSecure)
    }
}

/// What the interactive (scan / link / paste / NFC) flow refuses on top of the protocol rules
/// in `BIP70PaymentService`. Kept out of the service on purpose: the headless gift-card
/// purchase shares that service and shows no confirm screen, so these rules do not apply to it.
enum BIP70InteractivePolicy {
    /// Debug builds may fetch over plain http, which the local test server in
    /// `BIP70_TESTING.md` uses.
    static var allowsInsecureTransport: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// Whether sending must ask for the PIN / biometric first. A signed request follows the
    /// "spending confirmation" setting only while the wallet is unlocked (`sessionAuthenticated`:
    /// the PIN or biometric was given this session and the payment is not made from the lock
    /// screen); an unsigned one, or any request while locked, always asks.
    static func requiresAuthentication(isSecure: Bool,
                                       spendingConfirmationDisabled: Bool,
                                       sessionAuthenticated: Bool) -> Bool {
        !(isSecure && spendingConfirmationDisabled && sessionAuthenticated)
    }

    /// The longest note of an unsigned request a confirm screen shows, the ellipsis included, in UTF-16 units.
    static let unverifiedNoteMaxLength = 140

    /// The recipient's name every confirm screen of a fetched request shows (the old confirm screen and the new
    /// Send and Confirm). An unsigned request's name is whatever its issuer typed, so it is labelled unverified, and
    /// the label shows when no name was sent; a signed request's verified name carries 🔒, and a signed request
    /// without one has none. Every non-ASCII character is spelled out, so no name can pass for the lock.
    static func recipientName(merchantName: String?, isSecure: Bool) -> String? {
        let trimmed = merchantName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = trimmed.isEmpty ? nil : trimmed.spellingOutUnicodeNames
        guard isSecure else {
            guard let name else {
                return String(localized: "Unverified recipient",
                              comment: "Payment confirmation: unsigned payment request without a name")
            }
            return String(localized: "Unverified recipient: \(name)",
                          comment: "Payment confirmation: label of the recipient when an unsigned payment request or a payment link names one. %@ = the name the sender supplied, not verified.")
        }
        return name.map { "🔒 " + $0 }
    }

    /// The request's note as every confirm screen shows it. An unsigned request's note is its issuer's own text: on
    /// one line, capped at `unverifiedNoteMaxLength` and labelled, so it cannot pass for the app's wording.
    static func note(memo: String?, isSecure: Bool) -> String? {
        guard let memo, !memo.isEmpty else { return nil }
        guard !isSecure else { return memo.spellingOutUnicodeNames }
        let note = singleLine(memo, maxLength: unverifiedNoteMaxLength)
        return String(localized: "Unverified note: \(note)",
                      comment: "Payment confirmation: label of the note of an unsigned payment request. %@ = the note the sender wrote, not verified.")
    }

    /// What every confirm screen says when the request pays more than one address, which it shows only one of: how
    /// many, and for an unsigned request, which no signer answers for, each address with the amount it receives. nil
    /// for a request that pays one address.
    static func recipientsNotice(of confirmation: Confirmation, isSecure: Bool) -> String? {
        let count = addressCount(of: confirmation)
        guard count > 1 else { return nil }
        let format = String(localized: "This payment goes to %ld addresses.",
                            comment: "Payment confirmation: notice that a payment request pays several addresses. %ld = how many addresses.")
        var lines = [String.localizedStringWithFormat(format, count)]
        if !isSecure {
            lines += BIP70ConfirmationBox(confirmation).recipientLines
        }
        return lines.joined(separator: "\n")
    }

    /// One line, capped: line breaks and runs of whitespace become a single space before the text is sanitized, then
    /// the result is cut to `maxLength` UTF-16 units, the ellipsis included, without splitting a composed character.
    static func singleLine(_ text: String, maxLength: Int) -> String {
        let line = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
            .spellingOutUnicodeNames
        let utf16 = line as NSString
        guard utf16.length > maxLength else { return line }
        let cut = utf16.rangeOfComposedCharacterSequence(at: maxLength - 1).location
        return utf16.substring(to: cut) + "…"
    }

    /// Different addresses among the request's outputs.
    static func addressCount(of confirmation: Confirmation) -> Int {
        Set(confirmation.recipients.map(\.address)).count
    }

    /// The amount each different address receives, in the order the request first names it.
    static func subtotals(of confirmation: Confirmation) -> [(address: String, amount: UInt64)] {
        var order: [String] = []
        var sums: [String: UInt64] = [:]
        for recipient in confirmation.recipients {
            if sums[recipient.address] == nil { order.append(recipient.address) }
            sums[recipient.address, default: 0] += recipient.amount
        }
        return order.map { (address: $0, amount: sums[$0] ?? 0) }
    }

    /// Checked on the fetched and verified request, before the confirm screen. The
    /// `payment_url` is checked here so an http one is refused before anything is built; the
    /// request URL and its hops are the transport's (`requiresHTTPS`). A `payment_url` that is
    /// present but does not parse is refused, so the request is never paid without the Payment
    /// message it asks for.
    static func check(_ confirmation: Confirmation, allowsInsecureTransport: Bool) throws {
        if confirmation.paymentURL == nil, let raw = confirmation.request.details.paymentURL, !raw.isEmpty {
            throw BIP70Error.malformedRequest
        }
        if !allowsInsecureTransport, let paymentURL = confirmation.paymentURL,
           !PaymentProtocolTransport.isHTTPS(paymentURL) {
            throw BIP70Error.insecureTransport
        }
    }
}

/// Opaque carrier for a completed `SendResult`.
@objc(DWBIP70SendResultBox)
final class BIP70SendResultBox: NSObject {
    let result: SendResult
    init(_ result: SendResult) { self.result = result }

    @objc var txidHexDisplay: String { result.txidHexDisplay }
    /// Wire-order txid (`Transaction.txHashData` convention) for the retyped
    /// send-success delegate; `result.txHashDisplay` reversed.
    @objc var txidWire: Data { Data(result.txHashDisplay.reversed()) }
    @objc var callbackURL: URL? { result.callbackURL }
    @objc var ackMemo: String? { result.ackMemo }
}

@objc(DWBIP70InteractiveCoordinator)
final class BIP70InteractiveCoordinator: NSObject {

    /// NSError code of a request the app refused by rule (not https), as opposed to one that
    /// failed to load or verify.
    static let refusalErrorCode = 3
    private static let errorDomain = "org.dashfoundation.dash.bip70"

    private let service: BIP70PaymentService
    private let allowsInsecureTransport: Bool
    private var fetchTask: Task<Void, Never>?

    @objc override convenience init() {
        let allowsInsecureTransport = BIP70InteractivePolicy.allowsInsecureTransport
        self.init(service: BIP70PaymentService.makeForCurrentWallet(requiresHTTPS: !allowsInsecureTransport),
                  allowsInsecureTransport: allowsInsecureTransport)
    }

    init(service: BIP70PaymentService, allowsInsecureTransport: Bool) {
        self.service = service
        self.allowsInsecureTransport = allowsInsecureTransport
        super.init()
    }

    /// A fetch nobody waits for any more is not left downloading.
    deinit {
        fetchTask?.cancel()
    }

    @objc func cancelFetch() {
        fetchTask?.cancel()
    }

    /// `BIP70InteractivePolicy.requiresAuthentication` for the ObjC payment processor, read
    /// off the output it is about to send.
    @objc(requiresAuthenticationForPaymentOutput:spendingConfirmationDisabled:sessionAuthenticated:)
    static func requiresAuthentication(for output: DWPaymentOutput,
                                       spendingConfirmationDisabled: Bool,
                                       sessionAuthenticated: Bool) -> Bool {
        BIP70InteractivePolicy.requiresAuthentication(isSecure: output.isSecure,
                                                      spendingConfirmationDisabled: spendingConfirmationDisabled,
                                                      sessionAuthenticated: sessionAuthenticated)
    }

    /// Whether `error` (as delivered by `fetchAndVerify`) is a refusal by rule.
    @objc(isRefusalError:)
    static func isRefusal(_ error: NSError) -> Bool {
        error.domain == errorDomain && error.code == refusalErrorCode
    }

    /// Fetch + verify, then apply the interactive rules. No build, no spend.
    func prepare(requestURL: URL, scheme: String, callbackScheme: String?,
                 network: PaymentNetwork) async throws -> Confirmation {
        try await Self.prepare(service: service, allowsInsecureTransport: allowsInsecureTransport,
                               requestURL: requestURL, scheme: scheme, callbackScheme: callbackScheme,
                               network: network)
    }

    /// Takes what it needs instead of `self`, so a fetch in flight doesn't keep the coordinator
    /// alive past `deinit`'s cancel.
    private static func prepare(service: BIP70PaymentService, allowsInsecureTransport: Bool,
                                requestURL: URL, scheme: String, callbackScheme: String?,
                                network: PaymentNetwork) async throws -> Confirmation {
        let confirmation = try await service.prepareForConfirmation(
            from: requestURL, scheme: paymentProtocolScheme(scheme), network: network,
            callbackScheme: callbackScheme)
        try BIP70InteractivePolicy.check(confirmation, allowsInsecureTransport: allowsInsecureTransport)
        return confirmation
    }

    /// Fetch + verify a BIP70 request (no build, no spend). Completion fires on the main thread.
    @objc(fetchAndVerifyWithRequestURL:scheme:callbackScheme:completion:)
    func fetchAndVerify(requestURL: URL,
                        scheme: String,
                        callbackScheme: String?,
                        completion: @escaping (BIP70ConfirmationBox?, NSError?) -> Void) {
        let service = service
        let allowsInsecureTransport = allowsInsecureTransport
        fetchTask?.cancel()
        fetchTask = Task {
            do {
                let network = try PaymentNetworkResolver.current()
                let confirmation = try await BIP70InteractiveCoordinator.prepare(
                    service: service, allowsInsecureTransport: allowsInsecureTransport,
                    requestURL: requestURL, scheme: scheme, callbackScheme: callbackScheme, network: network)
                await MainActor.run { completion(BIP70ConfirmationBox(confirmation), nil) }
            } catch {
                await MainActor.run { completion(nil, BIP70InteractiveCoordinator.nsError(error)) }
            }
        }
    }

    /// Build → broadcast → POST the Payment. The caller must have authenticated already (the
    /// interactive path PIN-gates before calling this). Completion fires on the main thread.
    @objc(confirmAndSend:completion:)
    func confirmAndSend(_ box: BIP70ConfirmationBox,
                        completion: @escaping (BIP70SendResultBox?, NSError?) -> Void) {
        Task {
            do {
                let result = try await SendInFlight.holding { try await service.confirmAndSend(box.confirmation) }
                // Record BEFORE the ObjC completion fires the send-success
                // delegate, so the success screen's registry fallback is
                // already populated. The pure BIP70 layer can't write the
                // registry itself (it is deliberately SDK/DW-free).
                WalletSendService.shared.recentSends.record(
                    txidWire: Data(result.txHashDisplay.reversed()),
                    address: result.primaryAddress,
                    amount: result.amount,
                    fee: result.fee)
                await MainActor.run { completion(BIP70SendResultBox(result), nil) }
            } catch BIP70Error.feeAboveConfirmed(let builtFee) {
                // Nothing was sent. The confirm screen is shown again with the built fee.
                do {
                    let repriced = BIP70ConfirmationBox(
                        try box.confirmation.confirmingFee(builtFee),
                        notice: BIP70Error.feeAboveConfirmed(builtFee: builtFee).errorDescription)
                    await MainActor.run { completion(nil, Self.feeChangedError(repriced)) }
                } catch {
                    await MainActor.run { completion(nil, Self.nsError(error)) }
                }
            } catch {
                await MainActor.run { completion(nil, Self.nsError(error)) }
            }
        }
    }

    /// The error code of a send refused because the built fee is above the confirmed one. Its
    /// `repricedConfirmationKey` carries the confirmation to show again.
    @objc static let feeChangedErrorCode = 4
    @objc static let repricedConfirmationKey = "DWBIP70RepricedConfirmation"

    static func feeChangedError(_ repriced: BIP70ConfirmationBox) -> NSError {
        NSError(domain: errorDomain, code: feeChangedErrorCode, userInfo: [
            NSLocalizedDescriptionKey: BIP70Error.feeAboveConfirmed(builtFee: repriced.estimatedFee).errorDescription ?? "",
            repricedConfirmationKey: repriced,
        ])
    }

    // MARK: - Helpers

    /// The payment protocol a request is fetched for. A whole https URL (BIP73) names where the
    /// request is, not its currency: the wallet asks it for a Dash request. A cleartext one is
    /// not taken for Dash: anyone on the path could rewrite what it returns.
    static func paymentProtocolScheme(_ scheme: String) -> String {
        switch scheme.lowercased() {
        case "pay", "dashwallet", "https": return "dash"
        default: return scheme.lowercased()
        }
    }

    static func nsError(_ error: Error) -> NSError {
        if let bip = error as? BIP70Error {
            return NSError(domain: errorDomain,
                           code: bip == .insecureTransport ? refusalErrorCode : 1,
                           userInfo: [NSLocalizedDescriptionKey: bip.errorDescription
                               ?? String(localized: "Payment failed",
                                   comment: "Pay a payment request (BIP70 merchant invoice): error when the payment failed for an unknown reason.")])
        }
        return error as NSError
    }
}
