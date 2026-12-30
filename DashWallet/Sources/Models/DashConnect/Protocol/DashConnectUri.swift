import Foundation
import SwiftDashSDK

enum DashConnectUri {
    /// Schemes of the DashConnect codes the wallet refuses. They stay
    /// registered, so a link of an older app is answered with the reason.
    private static let legacySchemes = ["dash-key:", "dash-st:"].map { Array($0.unicodeScalars) }
    /// The largest App Connect request the format defines today (a 64-byte
    /// label, four auth bindings with full-length names, two encryption
    /// bindings and every optional field) is 734 bytes. The rest is room for optional
    /// fields a newer app may add, which this decoder has to skip, at a
    /// decode cost that stays small.
    private static let maxAppConnectPayloadLength = 1024
    private static let appConnectVersion = "2"
    private static let maxCallbackLength = 512

    /// Whether `uri` is a `dash-key:` or `dash-st:` URI, whatever its version,
    /// network or body. The scheme compares case-insensitively and in
    /// scalars, so a combining mark after it does not hide it.
    static func isLegacyUri(_ uri: String) -> Bool {
        let scalars = uri.unicodeScalars
        return legacySchemes.contains { scheme in
            let head = scalars.prefix(scheme.count)
            return head.count == scheme.count && zip(head, scheme).allSatisfy { asciiLowercased($0) == $1 }
        }
    }

    // MARK: - dashpay://connect

    private static let dashpayUrlPrefix = Array("dashpay://".unicodeScalars)
    private static let connectHost = "connect"
    private static let signHost = "sign"
    /// Hosts of `dashpay:` links that other parts of the wallet read (an
    /// invitation, a contact's user code). They are not unknown verbs.
    private static let otherKnownDashpayHosts: Set<String> = ["invite", "user"]
    /// The whole URI, checked on the raw string before anything is decoded.
    private static let maxConnectUriBytes = 4096
    /// 1,024 bytes of body in unpadded base64url.
    private static let maxConnectBodyCharacters = 1366
    /// How much of the text after `dashpay://` `dashpayHost` reads.
    private static let maxAuthorityScalars = 256

    /// The lowercased host of a `dashpay://` URI, which names its verb, or nil
    /// for any other string. Scheme and host compare case-insensitively. A
    /// userinfo or port is dropped here so that `dashpay://connect:80` is
    /// still read as `connect` and refused by the parser, not as another
    /// link.
    ///
    /// This runs on any string before the connect parser's size limit, so it
    /// reads at most `maxAuthorityScalars` scalars after the scheme and its
    /// cost does not grow with the input. A real verb, userinfo and port fit
    /// well inside that; a longer authority is classified from its first
    /// scalars, which makes it an unknown verb, not a connect link.
    private static func dashpayHost(of uri: String) -> String? {
        let scalars = uri.unicodeScalars
        let head = Array(scalars.prefix(dashpayUrlPrefix.count))
        guard head.count == dashpayUrlPrefix.count,
              zip(head, dashpayUrlPrefix).allSatisfy({ asciiLowercased($0) == $1 }) else { return nil }
        let authority = Array(scalars.dropFirst(dashpayUrlPrefix.count).prefix(maxAuthorityScalars)
            .prefix { $0 != "/" && $0 != "?" && $0 != "#" })
        let afterUserinfo = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? []
        let host = afterUserinfo.prefix { $0 != ":" }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: host.map(asciiLowercased))
        return String(result)
    }

    private static func asciiLowercased(_ scalar: Unicode.Scalar) -> Unicode.Scalar {
        ("A" ... "Z").contains(scalar) ? Unicode.Scalar(scalar.value + 0x20)! : scalar
    }

    /// Whether `uri` is a `dashpay://connect` link. Only the verb is read;
    /// `parseConnectRequest` decides whether the rest is valid.
    static func isConnectUri(_ uri: String) -> Bool {
        dashpayHost(of: uri) == connectHost
    }

    /// Whether `uri` is a `dashpay://sign` link. Only the verb is read;
    /// `parseSignRequest` decides whether the rest is valid.
    static func isSignUri(_ uri: String) -> Bool {
        dashpayHost(of: uri) == signHost
    }

    /// Whether `uri` is a `dashpay://` link whose verb this wallet does not
    /// know (one a later DIP adds). The user should be told the link needs a
    /// newer wallet, not that it is not a Dash link.
    static func isUnsupportedDashpayVerb(_ uri: String) -> Bool {
        guard let host = dashpayHost(of: uri), !host.isEmpty else { return false }
        return host != connectHost && host != signHost && !otherKnownDashpayHosts.contains(host)
    }

    /// Parses `dashpay://connect?v=2&n=<m|t|d>&r=<base64url body>[&cb=<https URL>]`
    /// (DIP App Connect, "connect URI").
    static func parseConnectRequest(_ uri: String) throws -> AppConnectUri {
        let parameters = try readParameters(
            of: uri, verb: connectHost, maxBytes: maxConnectUriBytes, known: ["n", "v", "r", "cb"])

        return try finishAppConnectRequest(parameters) {
            guard let encoded = parameters["r"], !encoded.isEmpty else {
                throw AppConnectRequestError.invalid("request is missing")
            }
            // Before the decode, as everywhere.
            guard encoded.utf8.count <= maxConnectBodyCharacters else {
                throw AppConnectRequestError.invalid("request is too long")
            }
            // 1,366 characters decode to at most 1,024 bytes, the ceiling checked after.
            guard let payload = base64URLDecode(encoded) else {
                throw AppConnectRequestError.invalid("request is not canonical base64url")
            }
            return payload
        }
    }

    /// The parameters of a `dashpay://` URI with the shape both verbs share:
    /// at most `maxBytes` as it came, `verb` as its host, no userinfo, port,
    /// path or fragment, and a query.
    private static func readParameters(
        of uri: String, verb: String, maxBytes: Int, known: Set<String>
    ) throws -> [String: String] {
        // The raw string, before anything is decoded or split.
        guard uri.utf8.count <= maxBytes else {
            throw AppConnectRequestError.invalid("URI is too long")
        }
        guard dashpayHost(of: uri) == verb else {
            throw AppConnectRequestError.invalid("not a dashpay://\(verb) URI")
        }
        let rest = uri.unicodeScalars.dropFirst(dashpayUrlPrefix.count)
        guard !rest.contains("#") else {
            throw AppConnectRequestError.invalid("URI has a fragment")
        }
        let authority = rest.prefix { !["/", "?"].contains($0) }
        guard authority.count == verb.unicodeScalars.count else {
            throw AppConnectRequestError.invalid("URI has userinfo or a port")
        }
        // The path is empty, or a single `/` that is ignored.
        let afterAuthority = rest.dropFirst(authority.count)
        let path = afterAuthority.prefix { $0 != "?" }
        guard path.isEmpty || String(path) == "/" else {
            throw AppConnectRequestError.invalid("URI has a path")
        }
        let query = afterAuthority.dropFirst(path.count)
        guard query.first == "?" else {
            throw AppConnectRequestError.invalid("URI has no query")
        }
        return try appConnectParameters(query.dropFirst(), known: known)
    }

    // MARK: - dashpay://sign

    /// 1 to 20,410 bytes of transition, and the characters the longest one
    /// takes in unpadded base64url. The signed one must fit Platform's 20,480
    /// bytes, so 70 are left for the signature and its key's id.
    private static let maxTransitionLength = 20410
    private static let maxTransitionCharacters = 27214
    private static let maxExpiryDigits = 11
    private static let maxIdCharacters = 45
    private static let signParameters: Set<String> = ["v", "n", "exp", "st", "app", "cb"]

    /// Parses `dashpay://sign?v=2&n=<m|t|d>&exp=<seconds>&st=<base64url>[&app=<id>][&cb=<https URL>]`
    /// (DIP App Connect, "sign URI"), which came by `carrier`. Whether `exp`
    /// is in the future is not decided here, nor anything about the
    /// transition beyond its length.
    static func parseSignRequest(_ uri: String, carrier: AppSignCarrier) throws -> AppSignUri {
        let parameters = try readParameters(
            of: uri, verb: signHost, maxBytes: carrier.maxUriBytes, known: signParameters)
        let network = try versionAndNetwork(parameters)

        guard let expiry = parameters["exp"], (1 ... maxExpiryDigits).contains(expiry.utf8.count),
              expiry.utf8.allSatisfy({ (0x30 ... 0x39).contains($0) }), let expiresAt = UInt64(expiry) else {
            throw AppConnectRequestError.invalid("expiry is not Unix seconds")
        }
        guard let encoded = parameters["st"], !encoded.isEmpty else {
            throw AppConnectRequestError.invalid("transition is missing")
        }
        // Before the decode, as everywhere.
        guard encoded.utf8.count <= maxTransitionCharacters else {
            throw AppConnectRequestError.invalid("transition is too long")
        }
        guard let transition = base64URLDecode(encoded), !transition.isEmpty else {
            throw AppConnectRequestError.invalid("transition is not canonical base64url")
        }
        guard transition.count <= maxTransitionLength else {
            throw AppConnectRequestError.invalid("transition is too long")
        }
        return AppSignUri(
            network: network,
            expiresAt: expiresAt,
            transition: transition,
            appId: try parameters["app"].map(parseIdentifier),
            callback: try parameters["cb"].map(parseCallback))
    }

    /// The valid return link of a `sign` URI, also of one that is refused for
    /// something else; `nil` without one, or when the URI itself does not
    /// read.
    static func signCallback(of uri: String, carrier: AppSignCarrier) -> URL? {
        let parameters = try? readParameters(
            of: uri, verb: signHost, maxBytes: carrier.maxUriBytes, known: ["cb"])
        return parameters?["cb"].flatMap { try? parseCallback($0) }
    }

    /// A base58 id: at most 45 characters that decode to exactly 32 bytes and
    /// are the one encoding of them.
    private static func parseIdentifier(_ text: String) throws -> Data {
        guard text.utf8.count <= maxIdCharacters, let id = Data.identifier(fromBase58: text),
              id.count == 32, id.toBase58String() == text else {
            throw AppConnectRequestError.invalid("app is not an id")
        }
        return id
    }

    /// Canonical base64url (RFC 4648 section 5, no padding), or nil. Refused:
    /// `=`, `+`, `/`, anything outside the alphabet, a length of 1 mod 4, and
    /// non-zero bits in the last character, so each value has one encoding.
    static func base64URLDecode(_ string: String) -> Data? {
        let input = Array(string.utf8)
        guard input.count % 4 != 1 else { return nil }

        var output = Data()
        output.reserveCapacity(input.count * 3 / 4)
        var accumulator: UInt32 = 0
        var bits = 0
        for byte in input {
            let value: UInt32
            switch byte {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"): value = UInt32(byte - UInt8(ascii: "A"))
            case UInt8(ascii: "a") ... UInt8(ascii: "z"): value = UInt32(byte - UInt8(ascii: "a")) + 26
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): value = UInt32(byte - UInt8(ascii: "0")) + 52
            case UInt8(ascii: "-"): value = 62
            case UInt8(ascii: "_"): value = 63
            default: return nil
            }
            accumulator = accumulator << 6 | value
            bits += 6
            if bits >= 8 {
                bits -= 8
                output.append(UInt8(truncatingIfNeeded: accumulator >> UInt32(bits)))
                accumulator &= (1 << UInt32(bits)) - 1
            }
        }
        // What is left are the padding bits of the last character.
        guard accumulator == 0 else { return nil }
        return output
    }

    /// Splits a query on `&` and keeps the `known` parameters. Names and
    /// values are form-decoded before they are compared, as the app's
    /// `URLSearchParams` does; a repeated known parameter is invalid and
    /// unknown ones are ignored.
    private static func appConnectParameters(_ query: Substring.UnicodeScalarView, known: Set<String>) throws -> [String: String] {
        var parameters: [String: String] = [:]
        for item in query.split(separator: "&") {
            let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = formDecoded(parts[0])
            guard known.contains(name) else { continue }
            guard parameters[name] == nil else {
                throw AppConnectRequestError.invalid("query parameter \(name) is repeated")
            }
            parameters[name] = parts.count == 2 ? formDecoded(parts[1]) : ""
        }
        return parameters
    }

    /// `v`, then `n`: the two parameters both verbs require.
    private static func versionAndNetwork(_ parameters: [String: String]) throws -> DashConnectNetwork {
        guard parameters["v"] == appConnectVersion else {
            // The value is untrusted and unbounded: only a short number is echoed.
            let version = parameters["v"].map { (1 ... 3).contains($0.utf8.count) && $0.utf8.allSatisfy { (0x30 ... 0x39).contains($0) } ? $0 : "(unreadable)" }
            throw AppConnectRequestError.unsupported("URI version \(version ?? "(none)")")
        }
        guard let network = parameters["n"].flatMap(DashConnectNetwork.init(rawValue:)) else {
            throw AppConnectRequestError.invalid("unknown network")
        }
        return network
    }

    /// `v`, then `n`, then the body bytes, then `cb`, then the body decoder.
    private static func finishAppConnectRequest(_ parameters: [String: String],
                                                payload: () throws -> Data) throws -> AppConnectUri {
        let network = try versionAndNetwork(parameters)
        let body = try payload()
        guard body.count <= maxAppConnectPayloadLength else {
            throw AppConnectRequestError.invalid("request is too long")
        }
        let callback = try parameters["cb"].map(parseCallback)

        return AppConnectUri(request: try AppConnectRequest.decode(body), network: network, callback: callback)
    }

    /// `+` is a space and each well-formed `%XX` a byte; a `%` that is not
    /// followed by two hex digits stands as written. Bytes that are not
    /// UTF-8 come out as U+FFFD.
    private static func formDecoded(_ scalars: Substring.UnicodeScalarView) -> String {
        let source = Array(String(scalars).utf8)
        let hexValue = { (byte: UInt8) -> UInt8? in
            byte < 0x80 ? Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init) : nil
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(source.count)
        var index = 0
        while index < source.count {
            let byte = source[index]
            if byte == UInt8(ascii: "%"), index + 2 < source.count,
               let high = hexValue(source[index + 1]), let low = hexValue(source[index + 2]) {
                bytes.append(high << 4 | low)
                index += 3
            } else {
                bytes.append(byte == UInt8(ascii: "+") ? 0x20 : byte)
                index += 1
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `cb` is an absolute `https` URL without credentials, already
    /// form-decoded. The app's own check takes anything a browser's URL
    /// parser repairs or percent-encodes; this refuses what `URLComponents`
    /// does not take as written, and takes a host only when it is a plain
    /// lowercase DNS name (see `isPlainHostName`) and a port only when it is
    /// a port. The host is what the user will be shown. In one case this is
    /// the looser side: an `xn--` label that is not valid punycode passes
    /// here and not in the app.
    private static func parseCallback(_ text: String) throws -> URL {
        guard text.utf16.count <= maxCallbackLength,
              let components = URLComponents(string: text, encodingInvalidCharacters: false),
              components.scheme?.lowercased() == "https",
              // Presence, not the decoded value: that is nil for bytes that are not UTF-8.
              components.rangeOfUser == nil, components.rangeOfPassword == nil,
              let hostRange = components.rangeOfHost, isPlainHostName(text[hostRange]),
              components.rangeOfPort == nil || components.port.map({ (0 ... 65535).contains($0) }) == true,
              let url = components.url else {
            throw AppConnectRequestError.invalid("callback is not an https URL without credentials")
        }
        return url
    }

    /// Dot-separated labels of lowercase ASCII letters, digits and hyphens,
    /// none of them empty, the last one starting with a letter. That leaves
    /// out IP addresses in every spelling (`[::1]`, `1.2.3.4`, `2130706433`,
    /// `1.2.3.0x4`), bracketed text, which `URL.host` reads back without the
    /// brackets, percent-encoding, and capitals, which a browser lowercases
    /// (`paypaI.com` opens `paypai.com`). Whether an `xn--` label is valid
    /// punycode is not checked.
    private static func isPlainHostName(_ host: Substring) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let isLetter = { (scalar: Unicode.Scalar) in ("a" ... "z").contains(scalar) }
        return labels.allSatisfy { label in
            !label.isEmpty && label.unicodeScalars.allSatisfy { isLetter($0) || ("0" ... "9").contains($0) || $0 == "-" }
        } && labels.last?.unicodeScalars.first.map(isLetter) == true
    }
}
