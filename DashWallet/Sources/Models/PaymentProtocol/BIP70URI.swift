//
//  BIP70URI.swift
//  DashWallet
//
//  BIP70 payment-protocol — `dash:`/BIP72 URI parser (Layer 5).
//
//  Replaces DashSync's `DSPaymentRequest` URI parsing: `init?(_:)` is the strict URI form the
//  BIP70 orchestrator consumes (notably the BIP72 `r=` request URL and the `?sender=` callback
//  scheme); `init?(paymentString:)` is the wider payment-string form the interactive entries
//  (QR / pasteboard / NFC / deeplink) consume — it additionally classifies bare address/key
//  candidates and plain http(s) BIP73 request URLs. It does NOT fetch and does NOT validate
//  addresses (that's the caller's job, against the current network).
//
//  Pure: Foundation only. Mirrors `DWPaymentInputBuilder.m` / `DSPaymentRequest.m`:
//  `pay:` → `dash:` normalization, `dashwallet:`/`bitcoin:` accepted, percent-decoded query.
//

import Foundation

struct BIP70URI {
    /// How the input classified. `.paymentURI` = explicit `dash:`/`bitcoin:` URI; `.bareAddress` =
    /// schemeless candidate (implicit dash — an address or key string, unvalidated here);
    /// `.bip73URL` = a plain http(s) payment-request URL scanned/pasted whole (BIP73).
    enum Kind {
        case paymentURI
        case bareAddress
        case bip73URL
    }

    let kind: Kind
    /// Normalized payment scheme token: "dash" (default) or "bitcoin"; "http"/"https" for BIP73.
    /// Drives L3 content types.
    let scheme: String
    /// Fallback / plain-send address (BIP21/BIP72 carry it before the `?`). nil for `dash:?r=…`.
    let address: String?
    /// `?amount=` parsed from decimal DASH to duffs. Authoritative amount for a BIP70 send still
    /// comes from the signed `PaymentDetails`; this is for the plain-send fallback / UI hints.
    let amount: UInt64?
    /// The decoded value of every `amount`/`req-amount` the link names, in any letter case, unparsed; a caller that
    /// must not guess which one counts reads this instead of `amount`.
    let amountTexts: [String]
    /// An `amount` was given that is not one the wallet can pay: repeated, empty, unreadable, negative, or above
    /// the coin supply. Not the same as no amount: the payer did not ask for an open amount.
    let hasInvalidAmount: Bool
    let label: String?
    let message: String?
    /// `?r=` BIP72 payment-request URL — the BIP70 trigger. For `.bip73URL` it's the input itself.
    let r: URL?
    /// `?sender=` x-callback-url scheme to open after a successful send.
    let callbackScheme: String?
    /// `?user=` DashPay username. Parse-side value carry only — DashPay flows are deferred (C10).
    let dashpayUsername: String?
    /// `?currency=` requested fiat code (our own receive screen emits it alongside `local=`).
    let fiatCurrencyCode: String?
    /// `?local=` requested fiat amount. `NSString.floatValue` semantics for `DSPaymentRequest`
    /// parity (unparseable → 0). nil when the param is absent.
    let fiatAmount: Float?
    /// Keys carrying the `req-` prefix (params the request demands; amount immutability etc.).
    let requiredFields: Set<String>
    /// A `req-sender` that names no app scheme, is given twice, or disagrees with `sender`: no
    /// callback can be the one the request demands.
    let hasUnmetCallbackRequirement: Bool

    /// The parameters a payment honours. BIP21: a `req-` parameter outside them makes the URI
    /// unpayable. `user`, `currency` and `local` are read but no payment applies them, so they can
    /// only be optional. `IS` (InstantSend, Dash Android's `req-IS`) is met by every payment: the
    /// network locks transactions automatically.
    static let understoodFields: Set<String> = ["amount", "label", "message", "r", "sender", "IS"]

    var hasUnsupportedRequirement: Bool {
        hasUnmetCallbackRequirement || !requiredFields.isSubset(of: Self.understoodFields)
    }

    /// true ⇒ BIP70 protocol flow (fetch `r`); false ⇒ plain BIP21 address send.
    var isBIP70: Bool { r != nil }

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return nil }

        // Scheme normalization (pay: → dash:). `dashwallet:` is only the plain `dash:` alias here;
        // the `dashwallet://pay=` deep-link form is not parsed (`pay=` stays in the address) —
        // see `ParsedPaymentURI.deepLinkPaymentString`.
        switch trimmed[..<colon].lowercased() {
        case "pay", "dash", "dashwallet": scheme = "dash"
        case "bitcoin": scheme = "bitcoin"
        default: return nil
        }
        kind = .paymentURI

        // Strip the scheme + optional "//", then split the address from the query.
        var rest = String(trimmed[trimmed.index(after: colon)...])
        if rest.hasPrefix("//") { rest = String(rest.dropFirst(2)) }

        // BIP21 introduces the query with `?`, but wallets and payment pages in
        // the wild also emit `dash:<address>&amount=…`. Splitting only on `?`
        // left the whole tail inside the address, which then failed validation
        // and the scan was rejected outright rather than losing just the amount.
        // Accept whichever separator comes first; `&` is already the pair
        // separator below, so a leading one yields the same key/value list.
        let addressPart: String
        let queryPart: String?
        if let q = rest.firstIndex(where: { $0 == "?" || $0 == "&" }) {
            addressPart = String(rest[..<q])
            queryPart = String(rest[rest.index(after: q)...])
        } else {
            addressPart = rest
            queryPart = nil
        }
        address = addressPart.isEmpty ? nil : (addressPart.removingPercentEncoding ?? addressPart)

        // Parse the query string.
        var amount: UInt64?
        var amountTexts: [String] = []
        var hasInvalidAmount = false
        var amountSeen = false
        var requestSeen = false
        var label: String?
        var message: String?
        var r: URL?
        var senders: [String] = []
        var requiredSenders: [String] = []
        var dashpayUsername: String?
        var fiatCurrencyCode: String?
        var fiatAmount: Float?
        var requiredFields: Set<String> = []

        for pair in queryPart?.split(separator: "&") ?? [] {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawKey = kv.first else { continue }
            let key = String(rawKey).removingPercentEncoding ?? String(rawKey)
            let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""

            if key.hasPrefix("req-") { requiredFields.insert(String(key.dropFirst(4))) }

            if ["amount", "req-amount"].contains(key.lowercased()) { amountTexts.append(value) }

            switch key {
            case "amount", "req-amount":
                // One amount, under either spelling: a second one is a conflict, not an override.
                hasInvalidAmount = hasInvalidAmount || amountSeen
                amountSeen = true
                amount = Self.duffs(fromDecimalDash: value)
                hasInvalidAmount = hasInvalidAmount || amount == nil
            case "label", "req-label": label = value
            case "message", "req-message": message = value
            case "r", "req-r":
                // One request: a second one is a conflict, and no request may then be paid, nor the
                // address in its place.
                if requestSeen {
                    r = nil
                    requiredFields.insert("r")
                } else {
                    r = URL(string: value)
                }
                requestSeen = true
            case "sender": senders.append(value)
            case "req-sender": requiredSenders.append(value)
            case "user", "req-user": dashpayUsername = value
            case "currency", "req-currency": fiatCurrencyCode = value
            case "local", "req-local": fiatAmount = (value as NSString).floatValue
            default: break
            }
        }

        self.amount = amount
        self.amountTexts = amountTexts
        // A required amount of nothing is no invoice the wallet can pay.
        self.hasInvalidAmount = hasInvalidAmount || (requiredFields.contains("amount") && amount == 0)
        self.label = label
        self.message = message
        self.r = r
        // An optional sender that is not a scheme an app can own is no callback; the rest of the
        // link still stands. A required one must name one app, and any optional one the same.
        if requiredSenders.isEmpty {
            callbackScheme = senders.last.flatMap(CallbackScheme.validated)
            hasUnmetCallbackRequirement = false
        } else {
            let required = requiredSenders.count == 1 ? CallbackScheme.validated(requiredSenders[0]) : nil
            let agrees = senders.allSatisfy { CallbackScheme.validated($0) == required }
            callbackScheme = agrees ? required : nil
            hasUnmetCallbackRequirement = required == nil || !agrees
        }
        self.dashpayUsername = dashpayUsername
        self.fiatCurrencyCode = fiatCurrencyCode
        self.fiatAmount = fiatAmount
        self.requiredFields = requiredFields
    }

    /// Payment-string parse for the interactive entries (QR / pasteboard / NFC / deeplink).
    /// Accepts everything `init?(_:)` does, plus schemeless candidates (implicit dash — bare
    /// addresses and WIF/BIP38 key strings, still zero validation here) and plain http(s) BIP73
    /// request URLs. nil for empty strings and unknown colon schemes (`mailto:` etc.) — unlike
    /// `DSPaymentRequest`, which stuffed every unknown scheme into `r` and let a doomed fetch
    /// produce the failure.
    init?(paymentString raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let colon = trimmed.firstIndex(of: ":") else {
            self.init(bareAddressCandidate: trimmed)
            return
        }
        if let uri = BIP70URI(trimmed) {
            self = uri
            return
        }
        // BIP73: a plain http(s) payment-request URL. Interior spaces get the same %20
        // courtesy DSPaymentRequest applied to the whole string (DSPaymentRequest.m:94-96).
        let scheme = trimmed[..<colon].lowercased()
        guard scheme == "http" || scheme == "https",
              let url = URL(string: trimmed.replacingOccurrences(of: " ", with: "%20")) else { return nil }
        self.init(bip73URL: url, scheme: String(scheme))
    }

    private init(bareAddressCandidate: String) {
        kind = .bareAddress
        scheme = "dash"
        address = bareAddressCandidate
        amount = nil
        amountTexts = []
        hasInvalidAmount = false
        label = nil
        message = nil
        r = nil
        callbackScheme = nil
        dashpayUsername = nil
        fiatCurrencyCode = nil
        fiatAmount = nil
        requiredFields = []
        hasUnmetCallbackRequirement = false
    }

    private init(bip73URL url: URL, scheme: String) {
        kind = .bip73URL
        self.scheme = scheme
        address = nil
        amount = nil
        amountTexts = []
        hasInvalidAmount = false
        label = nil
        message = nil
        r = url
        callbackScheme = nil
        dashpayUsername = nil
        fiatCurrencyCode = nil
        fiatAmount = nil
        requiredFields = []
        hasUnmetCallbackRequirement = false
    }

    /// Decimal DASH string → duffs (1 DASH = 100_000_000 duffs), via `Decimal` to avoid binary
    /// floating-point error, rounding **up** to the next duff for sub-duff remainders
    /// (`DSPaymentRequest.m:146` `NSRoundUp` parity). nil for an unparseable or negative amount,
    /// and for one above the coin supply, before it is narrowed.
    private static func duffs(fromDecimalDash value: String) -> UInt64? {
        // The whole token, not a numeric prefix: "1abc" or "1,000" is no amount.
        guard value.range(of: #"\A(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z"#, options: .regularExpression) != nil,
              let dash = Decimal(string: value, locale: Locale(identifier: "en_US_POSIX")), !dash.isNaN else { return nil }
        // An exponent past what `Decimal` holds comes back as NaN, which compares as no amount at all.
        let product = dash * Decimal(100_000_000)
        guard !product.isNaN else { return nil }
        let duffs = NSDecimalNumber(decimal: product).rounding(accordingToBehavior: roundUpToDuff)
        guard !duffs.decimalValue.isNaN,
              duffs.compare(NSDecimalNumber(value: kMaxDashSupplyDuffs)) != .orderedDescending else { return nil }
        return duffs.uint64Value
    }

    private static let roundUpToDuff = NSDecimalNumberHandler(roundingMode: .up,
                                                              scale: 0,
                                                              raiseOnExactness: false,
                                                              raiseOnOverflow: false,
                                                              raiseOnUnderflow: false,
                                                              raiseOnDivideByZero: false)
}
