//
//  DWParsedPaymentURI.swift
//  DashWallet
//
//  Immutable @objc record of one parsed payment string plus validity verdicts computed against
//  the app's current network (`WalletEnvironment`). The interactive ObjC payment flow (QR scan,
//  pasteboard/NFC, deeplink) reads THIS for every routing/validity decision; its send-side
//  projection is `DWPaymentIntent` — see `DWPaymentInput.attachParsedURI:`.
//
//  Parsing/validation live here and in the pure `BIP70URI` value type; this class only bridges to
//  ObjC and pins the address verdict to the current network so the ObjC sites stop threading a
//  `DSChain` for it.
//

import Foundation
import SwiftDashSDK

// MARK: - DashAddressClassifier

/// Decode a destination string into what it actually is on the wire. Lives
/// here (nonisolated) rather than on `SendViewModel` because the QR scan
/// pipeline classifies on its capture queue; `SendViewModel.classify`
/// forwards to this.
enum DashAddressClassifier {
    enum Kind: Equatable {
        case core
        case platform(PlatformGeneration)
        /// Carries the recipient's raw 43-byte Orchard payload so confirm
        /// flows don't re-decode the bech32m.
        case shielded(raw43: Data)
    }

    /// Which Platform address family an address belongs to. A network credits
    /// one or the other, by its protocol version (`PlatformRecipientPolicy`).
    enum PlatformGeneration: Equatable {
        /// P2PKH or P2SH: a 20-byte hash.
        case classical
        /// P2PQKH or P2PQSH: a 32-byte hash.
        case postQuantum
    }

    /// What a bech32m string (HRP `dash`/`tdash`) holds on the wire, with the network its HRP names.
    struct Bech32mAddress: Equatable {
        enum Form: Equatable {
            /// `isScript`: 0x80 (P2SH) rather than 0xb0 (P2PKH); `hash`: the 20-byte key or script hash.
            case platform(isScript: Bool, hash: Data)
            /// `isScript`: 0xd8 (P2PQSH) rather than 0x00 (P2PQKH); `hash`: the 32-byte key or script hash.
            case postQuantumPlatform(isScript: Bool, hash: Data)
            case shielded(raw43: Data)
        }

        let isMainnet: Bool
        let form: Form

        /// The address family of a Platform address; nil for a Shielded one.
        var platformGeneration: PlatformGeneration? {
            switch form {
            case .platform: return .classical
            case .postQuantumPlatform: return .postQuantum
            case .shielded: return nil
            }
        }

        /// A Platform address as the bytes the SDK takes (rs-dpp's `PlatformAddress::to_bytes`): the type byte 0x00
        /// P2PKH, 0x01 P2SH, 0x02 P2PQKH or 0x03 P2PQSH, then the hash; nil for a Shielded address.
        var platformStorageBytes: Data? {
            switch form {
            case .platform(let isScript, let hash): return Data([isScript ? 0x01 : 0x00]) + hash
            case .postQuantumPlatform(let isScript, let hash): return Data([isScript ? 0x03 : 0x02]) + hash
            case .shielded: return nil
            }
        }
    }

    /// The longest bech32m text a destination can have: a testnet Shielded address, the `tdash` HRP, the `1`
    /// separator, the 44-byte payload as 5-bit characters (71) and the 6-character checksum, 83 in all.
    static let maxBech32mLength = Bech32m.platformHrpTestnet.utf8.count + 1 + (44 * 8 + 4) / 5 + 6

    /// Decode a DIP-0018 bech32m string without reading the global network:
    /// - 21-byte payload with a wire type byte (0xb0 P2PKH / 0x80 P2SH) → `.platform`
    /// - 33-byte payload with a wire type byte (0x00 P2PQKH / 0xd8 P2PQSH) → `.postQuantumPlatform`
    /// - 44-byte payload `0x10` + 43 raw Orchard bytes → `.shielded`
    /// Anything else (a broken checksum, another HRP, another payload) → nil. A text longer than
    /// `maxBech32mLength` or with a non-ASCII character is refused before `decode` reads it, so a long pasted or
    /// linked text is never decoded and `Bech32m.decode` never sees a character without an ASCII value. Bech32m is
    /// all lowercase or all uppercase (BIP-173), so a text with both is refused before it is lowercased.
    static func decodeBech32m(_ text: String,
                              decode: (String) -> Bech32m.DecodeResult? = Bech32m.decode) -> Bech32mAddress? {
        guard let decoded = networkPayload(of: text, decode: decode), let form = form(ofPayload: decoded.payload)
        else { return nil }
        return Bech32mAddress(isMainnet: decoded.isMainnet, form: form)
    }

    private static func form(ofPayload payload: Data) -> Bech32mAddress.Form? {
        if payload.count == 21, payload[0] == 0xb0 || payload[0] == 0x80 {
            return .platform(isScript: payload[0] == 0x80, hash: payload.subdata(in: 1..<21))
        }
        if payload.count == 33, payload[0] == p2pqkhTypeByte || payload[0] == p2pqshTypeByte {
            return .postQuantumPlatform(isScript: payload[0] == p2pqshTypeByte, hash: payload.subdata(in: 1..<33))
        }
        // DIP-0018 shielded display form: 0x10 type byte + 43 raw Orchard
        // bytes (the encoding `PaymentsLandingViewModel.reloadShieldedAddress`
        // produces for our own address).
        if payload.count == 44, payload[0] == 0x10 {
            return .shielded(raw43: payload.subdata(in: 1..<44))
        }
        return nil
    }

    /// The payload of a bech32m text with the HRP `dash` or `tdash`, and the network that HRP names.
    private static func networkPayload(
        of text: String, decode: (String) -> Bech32m.DecodeResult?
    ) -> (isMainnet: Bool, payload: Data)? {
        guard text.utf8.count <= maxBech32mLength, text.utf8.allSatisfy({ $0 < 128 }),
              !isMixedCase(text),
              let decoded = decode(text.lowercased()) else { return nil }
        switch decoded.hrp {
        case Bech32m.platformHrp(mainnet: true): return (true, decoded.data)
        case Bech32m.platformHrp(mainnet: false): return (false, decoded.data)
        default: return nil
        }
    }

    /// True when an ASCII text has both an uppercase and a lowercase letter.
    private static func isMixedCase(_ text: String) -> Bool {
        text.utf8.contains { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) }
            && text.utf8.contains { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) }
    }

    /// - Base58Check L1 address (network-checked) → `.core`
    /// - bech32m HRP `dash`/`tdash` (current network), 21-byte payload with a
    ///   DIP-0018 wire type byte (0xb0 P2PKH / 0x80 P2SH) → `.platform(.classical)`
    /// - the same HRP, 33-byte payload with the type byte 0x00 (P2PQKH) or
    ///   0xd8 (P2PQSH) → `.platform(.postQuantum)`
    /// - bech32m, 44-byte payload `0x10` + 43 raw Orchard bytes → `.shielded`
    /// Anything else (wrong-network HRP included) → nil.
    static func classify(_ text: String) -> Kind? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.isValidDashAddressForCurrentNetwork {
            return .core
        }

        return classifyBech32m(trimmed, isMainnet: WalletEnvironment.isMainnet)
    }

    /// The bech32m forms of `classify(_:)`, judged for the given network.
    /// Text that mixes upper and lower case is no address (BIP-173): the SDK
    /// refuses it too.
    static func classifyBech32m(_ text: String, isMainnet: Bool) -> Kind? {
        // Mainnet HRP only on mainnet — devnet parses with the testnet HRP.
        guard let decoded = decodeBech32m(text), decoded.isMainnet == isMainnet else { return nil }
        switch decoded.form {
        case .platform: return .platform(.classical)
        case .postQuantumPlatform: return .platform(.postQuantum)
        case .shielded(let raw43): return .shielded(raw43: raw43)
        }
    }

    private static let p2pqkhTypeByte: UInt8 = 0x00
    private static let p2pqshTypeByte: UInt8 = 0xd8

    /// The bech32m text of a Platform address held as its storage bytes
    /// (rs-dpp's `PlatformAddress::to_bytes`: type byte 0x00 P2PKH, 0x01 P2SH,
    /// 0x02 P2PQKH, 0x03 P2PQSH, then the hash), or `nil` for other bytes.
    static func platformAddressText(storageBytes: Data, isMainnet: Bool) -> String? {
        let payload: Data?
        switch (storageBytes.count, storageBytes.first) {
        case (21, _): payload = Bech32m.bech32mPayload(fromStorageBytes: storageBytes)
        case (33, 0x02): payload = Data([p2pqkhTypeByte]) + storageBytes.dropFirst()
        case (33, 0x03): payload = Data([p2pqshTypeByte]) + storageBytes.dropFirst()
        default: payload = nil
        }
        return payload.flatMap { Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: isMainnet), data: $0) }
    }
}

@objc(DWParsedPaymentURI)
final class ParsedPaymentURI: NSObject {
    /// The trimmed input, verbatim.
    @objc let rawString: String
    /// "dash"/"bitcoin" for an explicit URI, "http"/"https" for a BIP73 URL, nil when unparseable.
    @objc let scheme: String?
    /// Percent-decoded address (or a bare key string) — UNVALIDATED; consult
    /// `isAddressValidForCurrentNetwork`. nil for `dash:?r=…` and unparseable inputs.
    @objc let address: String?
    /// Amount in duffs; 0 when absent or invalid.
    @objc let amount: UInt64
    /// An amount was given but is not payable (empty, unreadable, negative, above the supply). The
    /// address alone is then not a payment: paying it would drop the amount the payer asked for.
    @objc let hasInvalidAmount: Bool
    @objc let label: String?
    @objc let message: String?
    /// The BIP72 `r=` URL, or the whole BIP73 URL. nil when absent/unparseable — call sites fetch
    /// only when this is non-nil (the coordinator takes a non-optional `URL`).
    @objc let rURL: URL?
    /// The request was given as `req-r`, or more than once: only the merchant's request may be
    /// paid, never the embedded address in its place. Without a usable `rURL` nothing is payable.
    @objc let requiresRequest: Bool
    /// The amount was given as `req-amount`: an invoice, never an address to fill in alone.
    @objc let requiresAmount: Bool
    /// A `req-` parameter the wallet doesn't understand: per BIP21 nothing in the URI is payable.
    @objc let hasUnsupportedRequirement: Bool
    /// `sender=` x-callback-url scheme.
    @objc let callbackScheme: String?
    /// `user=` DashPay username (value carry only; DashPay deferred to C10).
    @objc let dashpayUsername: String?
    /// `currency=` requested fiat code.
    @objc let fiatCurrencyCode: String?
    /// `local=` requested fiat amount; 0 when absent.
    @objc let fiatAmount: Float
    /// false for bare schemeless inputs (implicit dash) — drives the invalid-QR error copy.
    @objc let hasExplicitScheme: Bool
    /// `String.isValidDashAddressForCurrentNetwork`, computed at parse time.
    /// Core (base58) only — the BIP70-fallback path still keys on this.
    @objc let isAddressValidForCurrentNetwork: Bool
    /// True when `address` is payable in ANY form this wallet supports on
    /// the current network: base58 Core, DIP-0018 bech32m Platform, or
    /// shielded. The QR scanner's accept gate.
    @objc let isAddressPayableForCurrentNetwork: Bool

    /// A link whose address may not fill a form by itself: a requirement the
    /// wallet cannot meet, an unpayable amount, or a merchant request it must
    /// fetch.
    @objc var refusesAddressAlone: Bool {
        hasUnsupportedRequirement || hasInvalidAmount || requiresRequest
    }

    /// Mirrors `DSPaymentRequest.isValidAsNonDashpayPaymentRequest` (dash-only arm; the `bitcoin:`
    /// arms are compiled out under `SHAPESHIFT_ENABLED`, undefined in this app), widened to accept
    /// every payable address form (bech32m Platform/Shielded included).
    @objc var isValidDashPaymentIntent: Bool {
        scheme == "dash" && !hasUnsupportedRequirement && !hasMalformedRequiredRequest
            && ((isAddressPayableForCurrentNetwork && !hasInvalidAmount && !requiresRequest) || rURL != nil)
    }

    /// The link requires its payment request and its URL is not one a request is fetched from in any build (an
    /// http(s) URL with a host, `BIP70URI.fetchableRequestURL`): nothing in the link is payable. Debug's allowance for
    /// an http request with a host is left to the transport.
    @objc var hasMalformedRequiredRequest: Bool {
        guard requiresRequest, let rURL else { return false }
        return BIP70URI.fetchableRequestURL(rURL) == nil
    }

    /// A plain https payment-request URL read whole (BIP73), the one form without a `dash:`
    /// scheme whose request the wallet fetches. Cleartext is not: nothing would vouch for the
    /// request it returns.
    @objc var isWholeRequestURL: Bool {
        scheme == "https" && PaymentProtocolTransport.isHTTPS(rURL)
    }

    /// Whether copied text mentions a payment link (`dash:`, `pay:`, `dashwallet:`, `bitcoin:`), a
    /// web URL, an address-like word followed by a query, or a query anywhere (`?` or, as
    /// `BIP70URI` also reads it, `&`, directly followed by a key), however the link around it is
    /// written and whether or not a recipient precedes the query.
    /// Such text is a payment, not prose: no address is picked out of it, since part of a link would
    /// pay without what the rest of it required, and an address inside a URL, a merchant request's
    /// among them, is a reference, not the payee.
    @objc(textMentionsPaymentLink:)
    static func textMentionsPaymentLink(_ text: String) -> Bool {
        text.range(of: #"(?i)(?:dashwallet:|dash:|bitcoin:|pay:\S|^[\s(<\[{"'`]*pay:|https?://\S|(?<![a-z0-9])[a-z0-9]{20,}+[?&]\S|[?&][a-z%])"#,
                   options: .regularExpression) != nil
    }

    /// The payment link copied text is, read whole: whitespace, trailing sentence punctuation and
    /// one enclosing pair of brackets or quotes aside. nil when the text is anything more.
    @objc(soleLinkIn:)
    static func soleLink(in text: String) -> String? {
        var link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = link.unicodeScalars.last, trailingPunctuation.contains(last) { link.removeLast() }
        if let (open, close) = enclosingPairs.first(where: { link.count > 2 && link.hasPrefix($0.0) && link.hasSuffix($0.1) }) {
            link = String(link.dropFirst(open.count).dropLast(close.count))
        }
        guard link.range(of: #"^(?i)(?:dashwallet|dash|pay):\S+$"#, options: .regularExpression) != nil
        else { return nil }
        return link
    }

    private static let enclosingPairs = [("(", ")"), ("<", ">"), ("[", "]"), ("{", "}"),
                                         ("\"", "\""), ("'", "'"), ("`", "`")]
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,;:!?")

    /// A merchant request the wallet fetches: one in a `dash:` URI it can pay, or a whole https
    /// URL. Another currency's `r=` is that currency's request, never fetched as Dash's.
    @objc var isFetchableDashRequest: Bool {
        rURL != nil && (isValidDashPaymentIntent || isWholeRequestURL)
    }

    private init(rawString: String,
                 scheme: String?,
                 address: String?,
                 amount: UInt64,
                 hasInvalidAmount: Bool,
                 label: String?,
                 message: String?,
                 rURL: URL?,
                 requiresRequest: Bool,
                 requiresAmount: Bool,
                 hasUnsupportedRequirement: Bool,
                 callbackScheme: String?,
                 dashpayUsername: String?,
                 fiatCurrencyCode: String?,
                 fiatAmount: Float,
                 hasExplicitScheme: Bool,
                 isAddressValidForCurrentNetwork: Bool,
                 isAddressPayableForCurrentNetwork: Bool) {
        self.rawString = rawString
        self.scheme = scheme
        self.address = address
        self.amount = amount
        self.hasInvalidAmount = hasInvalidAmount
        self.label = label
        self.message = message
        self.rURL = rURL
        self.requiresRequest = requiresRequest
        self.requiresAmount = requiresAmount
        self.hasUnsupportedRequirement = hasUnsupportedRequirement
        self.callbackScheme = callbackScheme
        self.dashpayUsername = dashpayUsername
        self.fiatCurrencyCode = fiatCurrencyCode
        self.fiatAmount = fiatAmount
        self.hasExplicitScheme = hasExplicitScheme
        self.isAddressValidForCurrentNetwork = isAddressValidForCurrentNetwork
        self.isAddressPayableForCurrentNetwork = isAddressPayableForCurrentNetwork
        super.init()
    }

    /// Parse any interactive payment string. **Total** — an unparseable input yields a
    /// rawString-only box with false verdicts (mirroring `DSPaymentRequest requestWithString:`,
    /// which always returns an object), so ObjC nil-messaging needs no special cases. A link whose
    /// amount or callback is invalid or given twice with different values, whose required label or
    /// message is given twice with different values, whose query is broken across lines or words, or
    /// that carries more than one payment request gets the same box: paying it would pay something
    /// other than what it asks. A malformed optional amount beside the link's one http(s) payment
    /// request leaves the amount to the merchant's request: the box
    /// keeps the request and drops the address, so a failed fetch never pays the address instead.
    @objc(parsePaymentString:)
    static func parse(paymentString raw: String) -> ParsedPaymentURI {
        parse(paymentString: raw, honorsCallback: false)
    }

    /// A link another app opened: its `sender` is called back after the payment, so a required
    /// one is met. Anything the wallet read itself (a scan, a paste, an NFC tag) calls no app back,
    /// so `req-sender` there is a requirement the wallet cannot meet.
    @objc(parseOpenedLinkString:)
    static func parse(openedLink raw: String) -> ParsedPaymentURI {
        parse(paymentString: raw, honorsCallback: true)
    }

    private static func parse(paymentString raw: String, honorsCallback: Bool) -> ParsedPaymentURI {
        let paymentString: String?
        switch deepLinkPaymentString(for: raw) {
        case .notAWrapper: paymentString = raw
        case .refused: paymentString = nil
        case .rewritten(let rewritten): paymentString = rewritten
        }
        guard let paymentString, let uri = BIP70URI(paymentString: paymentString) else {
            return ParsedPaymentURI(rawString: raw, scheme: nil, address: nil, amount: 0,
                                    hasInvalidAmount: false, label: nil, message: nil, rURL: nil, requiresRequest: false,
                                    requiresAmount: false,
                                    hasUnsupportedRequirement: false,
                                    callbackScheme: nil,
                                    dashpayUsername: nil, fiatCurrencyCode: nil, fiatAmount: 0,
                                    hasExplicitScheme: false, isAddressValidForCurrentNetwork: false,
                                    isAddressPayableForCurrentNetwork: false)
        }
        // The link's terms are judged as every reader judges them (`BIP70URI.amountSource`).
        guard let amountSource = uri.amountSource else { return refused(uri, rawString: raw) }

        let address = amountSource == .paymentRequest ? nil : uri.address
        let addressValid = address?.isValidDashAddressForCurrentNetwork ?? false
        let classified = address.flatMap(DashAddressClassifier.classify)
        // InstantSend and a callback are met only by a Core payment (`SendPairPolicy`): a link that requires either
        // for a Platform, Shielded or Identity destination cannot be honored, as the new Send refuses it too.
        // Judged on the link's own address, also when the merchant's request replaces it as the payee.
        let requiresCoreOnly = uri.requiredFields.contains("IS") || uri.requiredFields.contains("sender")
        let linkAddressIsCore = uri.address?.isValidDashAddressForCurrentNetwork ?? false
        let linkAddressIsOther = uri.address.flatMap(DashAddressClassifier.classify) != nil
            || isIdentityDestination(uri.address)
        let hasUnsupportedRequirement = uri.hasUnsupportedRequirement
            || (!honorsCallback && uri.requiredFields.contains("sender"))
            || (requiresCoreOnly && !linkAddressIsCore && linkAddressIsOther)

        return ParsedPaymentURI(rawString: raw,
                                scheme: uri.scheme,
                                address: address,
                                amount: uri.amount ?? 0,
                                hasInvalidAmount: uri.hasInvalidAmount,
                                label: uri.label,
                                message: uri.message,
                                rURL: uri.r,
                                requiresRequest: uri.requiredFields.contains("r") || amountSource == .paymentRequest,
                                requiresAmount: uri.requiredFields.contains("amount"),
                                hasUnsupportedRequirement: hasUnsupportedRequirement,
                                callbackScheme: uri.callbackScheme,
                                dashpayUsername: uri.dashpayUsername,
                                fiatCurrencyCode: uri.fiatCurrencyCode,
                                fiatAmount: uri.fiatAmount ?? 0,
                                hasExplicitScheme: uri.kind != .bareAddress,
                                isAddressValidForCurrentNetwork: addressValid,
                                isAddressPayableForCurrentNetwork: addressValid || classified != nil)
    }

    /// A link whose terms are left open (`BIP70URI.amountSource` is nil) stays a payment link that is refused, not
    /// text: nothing in it is payable (no request, no address), and its flags say why, as the readers word it: a
    /// conflicting amount is an invalid amount, more than one payment request an unusable required request, and a
    /// conflicting callback or required text or a broken query a requirement the wallet cannot meet. The address
    /// keeps its network verdict, as a malformed amount's box does, so a paste or an NFC tag reaches the processor,
    /// which refuses it with that reason; it is never payable on its own (`isAddressPayableForCurrentNetwork`).
    private static func refused(_ uri: BIP70URI, rawString raw: String) -> ParsedPaymentURI {
        let hasConflictingRequests = uri.paymentRequestCount > 1
        let hasOtherConflict = uri.hasConflictingCallback || uri.hasConflictingRequiredText || uri.hasMalformedQuery
        return ParsedPaymentURI(rawString: raw, scheme: uri.scheme, address: uri.address, amount: 0,
                                hasInvalidAmount: uri.hasInvalidAmount, label: nil, message: nil, rURL: nil,
                                requiresRequest: uri.requiredFields.contains("r") || hasConflictingRequests,
                                requiresAmount: uri.requiredFields.contains("amount"),
                                hasUnsupportedRequirement: uri.hasUnsupportedRequirement || hasOtherConflict,
                                callbackScheme: nil,
                                dashpayUsername: nil, fiatCurrencyCode: nil, fiatAmount: 0,
                                hasExplicitScheme: uri.kind != .bareAddress,
                                isAddressValidForCurrentNetwork: uri.address?.isValidDashAddressForCurrentNetwork ?? false,
                                isAddressPayableForCurrentNetwork: false)
    }

    /// A link's address that is an Identity ID on this network.
    private static func isIdentityDestination(_ address: String?) -> Bool {
        guard let address,
              case .success(let destination) = DestinationParser.parse(address, network: WalletEnvironment.networkKind)
        else { return false }
        return destination.type == .identityID
    }

    /// The link requires its payment request and that request is not one the transport fetches (an https URL with a
    /// host, `PaymentProtocolTransport.isHTTPS`): nothing in the link can be paid, and a reader says so.
    @objc var hasUnusableRequiredRequest: Bool {
        requiresRequest && !PaymentProtocolTransport.isHTTPS(rURL)
    }

    /// Whether the scanner fetches this code's payment request as soon as it is scanned: only a request the new Send
    /// keeps, a BIP73 http(s) URL scanned whole or a request `DestinationParser` keeps from a scanned link (a Core
    /// address or `dash:?r=`, under the link's rules). Anything else (a Platform, Shielded or Identity destination,
    /// a `bitcoin:` link, a link the new Send rejects) is not fetched, so its merchant is never contacted.
    @objc var prefetchesPaymentRequest: Bool {
        guard let rURL, DestinationParser.paymentRequestURL(rURL) != nil else { return false }
        if scheme == "http" || scheme == "https" { return true }
        guard case .success(let destination) = DestinationParser.parse(
            rawString, network: WalletEnvironment.networkKind) else { return false }
        // `rURL` is the request a fetch of this code contacts: only the one the new Send names counts.
        return destination.paymentRequestURL == rURL
    }

    /// True when `string` is an Identity ID, bare, in a `dash:` link or in a `dashwallet://pay=` link, which the QR
    /// scanner accepts for the external send. The link is read as `DestinationParser` reads it.
    @objc(isIdentityIDString:)
    static func isIdentityID(string: String) -> Bool {
        let network = WalletEnvironment.networkKind
        guard case .success(let destination) = DestinationParser.parse(string, network: network)
        else { return false }
        return destination.type == .identityID
    }

    /// The `dash:` URI that `DWURLParser`, the deep-link router, rewrites a `dashwallet://pay=…`
    /// link to. Read raw, `pay=<address>` would be taken for the address. A deep link is rewritten
    /// before it gets here, so this is a link the wallet read itself (a scan, a paste, an NFC tag):
    /// it keeps the address and the link's own parameters and loses `sender`, since no app asked
    /// for the payment. A pay link the router refused stays refused; anything else that is not a
    /// pay link (the plain `dashwallet:<address>` alias, which `BIP70URI` reads) is read as is.
    private static func deepLinkPaymentString(for raw: String) -> DeepLinkPayment {
        let link = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = "dashwallet:"
        guard link.lowercased().hasPrefix(scheme) else { return .notAWrapper }
        if let url = URL(string: link), let paymentURL = DWURLParser.paymentURL(forScannedLink: url) {
            return .rewritten(paymentURL.absoluteString)
        }
        // Only the bare alias (`dashwallet:<address>`) is read as is. Any other form the router
        // did not turn into a payment, a `//` link it refused or could not even parse among them,
        // is refused here too, never reread.
        return link.dropFirst(scheme.count).hasPrefix("/") ? .refused : .notAWrapper
    }

    private enum DeepLinkPayment {
        case notAWrapper
        case refused
        case rewritten(String)
    }

    /// The fetch-failed fallback: a copy without the BIP70 request URL (was the
    /// `request.r = nil` mutation). `isValidDashPaymentIntent` then collapses to address validity.
    @objc(uriByClearingRequestURL)
    func byClearingRequestURL() -> ParsedPaymentURI {
        ParsedPaymentURI(rawString: rawString,
                         scheme: scheme,
                         address: address,
                         amount: amount,
                         hasInvalidAmount: hasInvalidAmount,
                         label: label,
                         message: message,
                         rURL: nil,
                         requiresRequest: requiresRequest,
                         requiresAmount: requiresAmount,
                         hasUnsupportedRequirement: hasUnsupportedRequirement,
                         callbackScheme: callbackScheme,
                         dashpayUsername: dashpayUsername,
                         fiatCurrencyCode: fiatCurrencyCode,
                         fiatAmount: fiatAmount,
                         hasExplicitScheme: hasExplicitScheme,
                         isAddressValidForCurrentNetwork: isAddressValidForCurrentNetwork,
                         isAddressPayableForCurrentNetwork: isAddressPayableForCurrentNetwork)
    }
}
