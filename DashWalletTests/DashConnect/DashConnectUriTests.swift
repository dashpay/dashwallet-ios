import XCTest
@testable import dashpay

final class DashConnectUriTests: XCTestCase {
    // MARK: - Deep links

    // MARK: - Refused schemes

    /// Every spelling of a `dash-key:` / `dash-st:` code: version, network,
    /// body and case do not matter.
    static let legacyUris: [String] = {
        var uris = ["dash-key", "dash-st", "DASH-KEY", "Dash-St"].flatMap { scheme in
            ["m", "t", "d"].flatMap { network in
                ["1", "2", "3"].map { "\(scheme):abc?n=\(network)&v=\($0)" }
            }
        }
        uris += ["dash-key:", "dash-key:abc", "dash-key:?n=t&v=2", "dash-key:abc?v=%32&n=t", "dash-st://abc?n=t&v=1",
                 "dash-key:\u{301}abc?n=t&v=2", "dash-st:abc?" + String(repeating: "x", count: 10_000)]
        return uris
    }()

    func testEveryLegacyUriIsRecognised() {
        for uri in Self.legacyUris {
            XCTAssertTrue(DashConnectUri.isLegacyUri(uri), uri)
            XCTAssertFalse(DashConnectUri.isConnectUri(uri), uri)
        }
        for uri in [Self.connectVectorUri, "dash:XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy", "dash-key", "dash-keys:abc", "dash-stx:abc",
                    "dashpay://sign?v=2", "https://dash-key:80/", ""] {
            XCTAssertFalse(DashConnectUri.isLegacyUri(uri), uri)
        }
    }

    func testEveryLegacyUriIsRoutedToDashConnectToBeRefused() throws {
        for uri in Self.legacyUris {
            XCTAssertEqual(DashConnectDeepLink.uri(from: uri), uri)
            XCTAssertEqual(DashConnectDeepLink.uri(from: " \(uri)\n"), uri)
        }
        for uri in ["dash-key:abc?n=t&v=2", "DASH-KEY:abc?n=m&v=1", "dash-st:abc?n=t&v=1", "Dash-St:abc?n=m&v=1"] {
            let link = try url(uri)
            XCTAssertTrue(DWURLParser.canHandle(link), uri)
            XCTAssertTrue(DWURLParser.action(for: link) is DWURLDashConnectAction, uri)
        }
    }

    func testDeepLinkRejectsTheAppsOtherSchemes() throws {
        for uri in [
            "dash:XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy?amount=0.1",
            "dashwallet://scanqr",
            "dashpay://invite/abc",
            "pay:XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy",
            "https://yap.pr/login",
        ] {
            XCTAssertNil(DashConnectDeepLink.uri(from: try url(uri)), uri)
            XCTAssertFalse(DashConnectDeepLink.canHandle(try url(uri)), uri)
        }
    }

    // MARK: - Scanned codes

    func testScannedStringRejectsPaymentCodes() {
        for code in [
            "XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy",
            "dash:XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy?amount=0.1",
            "pay:XnhkeQZLtHqzYqbxLXaAvB9RLnKGrRWKgy",
            "dashpay://invite?assetlocktx=00",
            "https://yap.pr/login",
            "",
        ] {
            XCTAssertNil(DashConnectDeepLink.uri(from: code), code)
        }
    }

    private func url(_ string: String) throws -> URL {
        try XCTUnwrap(URL(string: string), "not a URL: \(string)")
    }

    // MARK: - App Connect request v2

    /// Yappr's published vectors (`vendor/platform-auth/src/app-connect/vectors.json`).
    private enum AppConnectVector {
        static let requestBytes = Data(hex: "0203e83cb927e85f96ae50a95ca3be21cc7a3755139a941b15d99b01af4fecf0d270f8833c7a2d58ab816c24ae915fe2aa94676588b467ba1e9f2b24c1a3df7fdb7805596170707202320201b0590e59269c6885acf71d27ddfce85187e2cc9736c42e958127cd35be6d38e80000000ba43b7400000001a2f7beb400023a0102a2a1b4ac6fef22ea2a1a68e8123644b357875f6b412c18109281c146e7b271bc000000003b9aca00000001a2f7beb4000770726f66696c650310a69b1b4f666681453dec3734667a5ab20421f8833c7a2d58ab816c24ae915fe2aa94676588b467ba1e9f2b24c1a3df7fdb78010608000001a128425c00")!
        static let requestUri = "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62"
        static let renewBytes = Data(hex: "0203e83cb927e85f96ae50a95ca3be21cc7a3755139a941b15d99b01af4fecf0d270f8833c7a2d58ab816c24ae915fe2aa94676588b467ba1e9f2b24c1a3df7fdb7805596170707201209296d642338cb3bfceeb554285462719e15f004d0579ce53ea77fb6d86cd9ab902320201b0590e59269c6885acf71d27ddfce85187e2cc9736c42e958127cd35be6d38e80000000ba43b7400000001a2f7beb4000310a69b1b4f666681453dec3734667a5ab20501010608000001a128425c00")!
        static let renewUri = "dashpay://connect?v=2&n=t&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByASCSltZCM4yzv87rVUKFRicZ4V8ATQV5zlPqd_tths2auQIyAgGwWQ5ZJpxohaz3HSfd_OhRh-LMlzbELpWBJ801vm046AAAAAukO3QAAAABove-tAADEKabG09mZoFFPew3NGZ6WrIFAQEGCAAAAaEoQlwA"
        static let appEphemeralPubKey = Data(hex: "03e83cb927e85f96ae50a95ca3be21cc7a3755139a941b15d99b01af4fecf0d270")!
        static let appId = Data(hex: "f8833c7a2d58ab816c24ae915fe2aa94676588b467ba1e9f2b24c1a3df7fdb78")!
        static let groupId = Data(hex: "b0590e59269c6885acf71d27ddfce85187e2cc9736c42e958127cd35be6d38e8")!
        static let dashpayContractId = Data(hex: "a2a1b4ac6fef22ea2a1a68e8123644b357875f6b412c18109281c146e7b271bc")!
        static let ownerId = Data(hex: "9296d642338cb3bfceeb554285462719e15f004d0579ce53ea77fb6d86cd9ab9")!
        static let connectionId = Data(hex: "a69b1b4f666681453dec3734667a5ab2")!
        static let createdAt: UInt64 = 1791676800000
        static let expiresAt: UInt64 = 1799452800000
    }

    func testDecodesThePublishedAppConnectRequest() throws {
        let request = try AppConnectRequest.decode(AppConnectVector.requestBytes)

        XCTAssertEqual(request, AppConnectRequest(
            appEphemeralPubKey: AppConnectVector.appEphemeralPubKey,
            appId: AppConnectVector.appId,
            label: "Yappr",
            identityHint: nil,
            authBindings: [
                .init(kind: .contractGroup, securityLevel: .critical, id: AppConnectVector.groupId,
                      totalBudget: 50_000_000_000, expiresAt: AppConnectVector.expiresAt, documentTypeName: nil),
                .init(kind: .documentType, securityLevel: .high, id: AppConnectVector.dashpayContractId,
                      totalBudget: 1_000_000_000, expiresAt: AppConnectVector.expiresAt, documentTypeName: "profile"),
            ],
            connectionId: AppConnectVector.connectionId,
            encryptionBindings: [.init(contractId: AppConnectVector.appId, purpose: .encryption)],
            isRenewal: false,
            createdAt: AppConnectVector.createdAt
        ))
    }

    func testParsesThePublishedAppConnectUri() throws {
        let parsed = try DashConnectUri.parseConnectRequest(AppConnectVector.requestUri)

        XCTAssertEqual(parsed.request, try AppConnectRequest.decode(AppConnectVector.requestBytes))
        XCTAssertEqual(parsed.network, .devnet)
        XCTAssertEqual(
            parsed.callback?.absoluteString,
            "https://yap.pr/connect?r=d77dc0da9df83a47755a15c42c5d9db9d7a7fd62")
    }

    func testParsesThePublishedRenewRequest() throws {
        let parsed = try DashConnectUri.parseConnectRequest(AppConnectVector.renewUri)

        XCTAssertEqual(parsed.request, try AppConnectRequest.decode(AppConnectVector.renewBytes))
        XCTAssertEqual(parsed.network, .testnet)
        XCTAssertNil(parsed.callback)
        XCTAssertTrue(parsed.request.isRenewal)
        XCTAssertEqual(parsed.request.identityHint, AppConnectVector.ownerId)
        XCTAssertEqual(parsed.request.authBindings.map(\.kind), [.contractGroup])
        XCTAssertEqual(parsed.request.encryptionBindings, [])
    }

    func testAppConnectUriQueryRules() {
        let base = AppConnectVector.renewUri
        // `n`, `v` and `cb` may each appear once; other parameters are ignored.
        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest(base + "&x=1&x=2"))
        for repeated in ["&n=t", "&v=2", "&cb=https%3A%2F%2Fa.example&cb=https%3A%2F%2Fa.example"] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(base + repeated), repeated) { error in
                guard case .invalid = error as? AppConnectRequestError else { return XCTFail("\(error)") }
            }
        }
        for callback in [
            "http%3A%2F%2Fyap.pr%2Fconnect", "https%3A%2F%2Fuser%3Apw%40yap.pr%2F", "https%3A%2F%2Fuser%40yap.pr%2F",
            // Credentials that do not decode as text are still credentials.
            "https%3A%2F%2F%25FF%40yap.pr%2F", "https%3A%2F%2Fyap.pr%25FF%40evil.example%2F",
            "https%3A%2F%2Fyap.pr%25FF%3A%25FF%40evil.example%2F",
            "yap.pr%2Fconnect", "https%3A%2F%2Fyap.pr%2F" + String(repeating: "a", count: 513 - "https://yap.pr/".count),
        ] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(base + "&cb=" + callback), callback) { error in
                guard case .invalid = error as? AppConnectRequestError else { return XCTFail("\(error)") }
            }
        }
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(base.replacingOccurrences(of: "n=t", with: "n=x"))) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("unknown network"))
        }
    }

    func testAnAppConnectPayloadAtTheCeilingIsReadAndOneOverIsNot() {
        // Padded with optional TLVs this decoder skips.
        let minimal = Self.appConnectHeader + Self.groupBinding + Self.createdAtTlv
        let padding = { (count: Int) -> Data in
            var data = Data()
            var left = count
            while left > 0 {
                let chunk = min(left, 257)
                data += Self.tlv(0x07, Data(repeating: 0, count: chunk - 2))
                left -= chunk
            }
            return data
        }
        let uri = { (payload: Data) in
            Self.connectUri(r: payload.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
        }

        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest(uri(minimal + padding(1024 - minimal.count))))
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(uri(minimal + padding(1025 - minimal.count)))) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("request is too long"))
        }
    }

    func testAppConnectQueryIsFormDecodedBeforeItIsRead() throws {
        let body = AppConnectVector.renewUri.components(separatedBy: "&r=")[1]
        let parse = { (query: String) in try DashConnectUri.parseConnectRequest("dashpay://connect?\(query)&r=\(body)") }

        XCTAssertEqual(try parse("%6E=t&%76=%32").network, .testnet)
        // An encoded name is still the same parameter.
        XCTAssertThrowsError(try parse("n=t&v=2&%76=1")) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("query parameter v is repeated"))
        }
        // A combining mark after a delimiter does not swallow it.
        XCTAssertEqual(try parse("v=2&\u{301}x=1&n=t").network, .testnet)

        // `+` is a space, which no parameter here may contain.
        XCTAssertEqual(try parse("n=t&v=2&cb=https://yap.pr/a-b").callback?.path, "/a-b")
        XCTAssertThrowsError(try parse("n=t&v=2&cb=https://yap.pr/a+b"))
        XCTAssertThrowsError(try parse("n=t&v=+2"))
        // Each sequence decodes on its own: the `%3F` here opens a query
        // even though `%FF` is not text, and the result is then not a URL
        // as written.
        XCTAssertEqual(try parse("n=t&v=2&cb=https://yap.pr/a%3Fr%3D1").callback?.query, "r=1")
        XCTAssertThrowsError(try parse("n=t&v=2&cb=https://yap.pr/a%3Fr%3D1%FF"))
        // A `%` without two hex digits stands as written, at the end too.
        XCTAssertThrowsError(try parse("n=t&v=2&cb=https://yap.pr/a%"))
        for version in ["%", "%4", ""] {
            XCTAssertThrowsError(try parse("n=t&v=" + version), version) { error in
                XCTAssertEqual(error as? AppConnectRequestError, .unsupported("URI version (unreadable)"))
            }
        }
        XCTAssertThrowsError(try parse("n=t&v=" + String(repeating: "9", count: 4))) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .unsupported("URI version (unreadable)"))
        }
    }

    func testAppConnectCallbackHostMustReadAsWritten() throws {
        let base = AppConnectVector.renewUri
        let exact = "https://yap.pr/" + String(repeating: "a", count: 512 - "https://yap.pr/".count)
        XCTAssertEqual(try DashConnectUri.parseConnectRequest(base + "&cb=" + exact).callback?.absoluteString, exact)

        // Decodes to `https://yap.pr%2F.evil.example/`: a host that only looks like yap.pr.
        for callback in ["https%3A%2F%2Fyap.pr%252F.evil.example%2F", "https%3A%2F%2Fyap.pr%2540evil.example%2F",
                         "https%3A%2F%2Fyap.pr%3A99999%2F", "https%3A%2F%2Fyap.pr%3A99999999999999999999%2F",
                         "https%3A%2F%2Fb%C3%BCcher.example%2F",
                         // Bracketed text reads back without its brackets.
                         "https%3A%2F%2F%5Byap.pr%5D%2F", "https%3A%2F%2F%5B%5D%2F", "https%3A%2F%2F%5Byap.pr%3Aevil.example%5D%2F",
                         // Addresses, in the spellings a browser takes.
                         "https%3A%2F%2F%5B%3A%3A1%5D%2F", "https%3A%2F%2F1.2.3.4%2F", "https%3A%2F%2F2130706433%2F",
                         "https%3A%2F%2F0x7f.1%2F", "https%3A%2F%2Ffoo.123%2F", "https%3A%2F%2F1.2.3.0x4%2F", "https%3A%2F%2F0x7f000001%2F",
                         // A browser lowercases the host: `paypaI.com` opens `paypai.com`.
                         "https%3A%2F%2FpaypaI.com%2F", "https%3A%2F%2FYAP.PR%2F",
                         "https%3A%2F%2Fyap..pr%2F", "https%3A%2F%2Fyap.pr.%2F", "https%3A%2F%2Fyap_pr.example%2F"] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(base + "&cb=" + callback), callback)
        }
        // An international host is written in its ASCII form.
        XCTAssertEqual(
            try DashConnectUri.parseConnectRequest(base + "&cb=https%3A%2F%2Fxn--bcher-kva.example%3A8443%2F").callback?.port,
            8443)
    }

    // The renew request in pieces: header, then one TLV per element.
    private static let appConnectHeader = AppConnectVector.renewBytes.prefix(1 + 33 + 32 + 1 + 5)
    private static let groupBinding = tlv(0x02, Data([2, 1]) + AppConnectVector.groupId + u64(50_000_000_000) + u64(0))
    private static let createdAtTlv = tlv(0x06, u64(AppConnectVector.createdAt))

    private static func tlv(_ type: UInt8, _ value: Data) -> Data {
        Data([type, UInt8(value.count)]) + value
    }

    private static func u64(_ value: UInt64) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func authBinding(kind: UInt8, level: UInt8, id: UInt8, budget: UInt64 = 1, tail: Data = Data()) -> Data {
        tlv(0x02, Data([kind, level]) + Data(repeating: id, count: 32) + u64(budget) + u64(0) + tail)
    }

    private func decodeAppConnect(_ parts: Data...) throws -> AppConnectRequest {
        try AppConnectRequest.decode(parts.reduce(Self.appConnectHeader, +))
    }

    private func assertInvalid(_ parts: Data..., file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try AppConnectRequest.decode(parts.reduce(Self.appConnectHeader, +)), file: file, line: line) { error in
            guard case .invalid = error as? AppConnectRequestError else {
                return XCTFail("expected invalid, got \(error)", file: file, line: line)
            }
        }
    }

    private func assertUnsupported(_ parts: Data..., file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try AppConnectRequest.decode(parts.reduce(Self.appConnectHeader, +)), file: file, line: line) { error in
            guard case .unsupported = error as? AppConnectRequestError else {
                return XCTFail("expected unsupported, got \(error)", file: file, line: line)
            }
        }
    }

    func testTheSmallestAppConnectRequestDecodes() throws {
        let request = try decodeAppConnect(Self.groupBinding, Self.createdAtTlv)
        XCTAssertEqual(request.authBindings.count, 1)
        XCTAssertNil(request.authBindings[0].expiresAt)
        XCTAssertNil(request.identityHint)
        XCTAssertNil(request.connectionId)
        XCTAssertFalse(request.isRenewal)
    }

    func testUnknownOddTlvsAreSkippedAndUnknownEvenOnesRefuse() throws {
        // 0x07 and 0x09 are unknown and optional; 0x07 may even repeat.
        let request = try decodeAppConnect(
            Self.groupBinding, Self.createdAtTlv,
            Self.tlv(0x07, Data([1])), Self.tlv(0x07, Data()), Self.tlv(0x09, Data([1, 2, 3])))
        XCTAssertEqual(request, try decodeAppConnect(Self.groupBinding, Self.createdAtTlv))

        assertUnsupported(Self.groupBinding, Self.createdAtTlv, Self.tlv(0x08, Data()))
        // An unknown binding kind is a newer format too.
        assertUnsupported(Self.authBinding(kind: 3, level: 2, id: 1), Self.createdAtTlv)
        // So is another body version.
        XCTAssertThrowsError(try AppConnectRequest.decode(Data([0x03]) + Self.appConnectHeader.dropFirst())) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .unsupported("request version 3"))
        }
    }

    func testAnUnknownMandatoryPartOutranksABrokenRule() {
        let badLevel = Self.authBinding(kind: 0, level: 1, id: 1)
        let unknownKind = Self.authBinding(kind: 7, level: 2, id: 2)
        let unknownTlv = Self.tlv(0x08, Data())
        let encryption = { (purpose: UInt8) in Self.tlv(0x04, Data(repeating: 1, count: 32) + Data([purpose])) }

        // Alone, each of these is a broken rule...
        assertInvalid(badLevel, Self.createdAtTlv)
        assertInvalid(Self.groupBinding, encryption(3), Self.createdAtTlv)
        // ...and still a newer format when something unknown follows.
        assertUnsupported(badLevel, Self.createdAtTlv, unknownTlv)
        assertUnsupported(badLevel, unknownKind)
        assertUnsupported(Self.groupBinding, Self.groupBinding, Self.createdAtTlv, unknownTlv)
        assertUnsupported(Self.groupBinding, encryption(3), Self.createdAtTlv, unknownTlv)
        assertUnsupported(Self.authBinding(kind: 2, level: 1, id: 1, budget: 0), Self.createdAtTlv, unknownTlv)

        let offCurve = Data([0x02]) + Data([0x02]) + Data(repeating: 0xFF, count: 32) + AppConnectVector.appId
        let badLabel = Data([3]) + Data("a\nb".utf8)
        XCTAssertThrowsError(try AppConnectRequest.decode(
            offCurve + badLabel + Self.groupBinding + Self.createdAtTlv + unknownTlv)) { error in
                guard case .unsupported = error as? AppConnectRequestError else { return XCTFail("\(error)") }
            }
        let name = { (text: String) in Data([UInt8(text.utf8.count)]) + Data(text.utf8) }
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: name("pro file")), Self.createdAtTlv)
        assertUnsupported(Self.authBinding(kind: 1, level: 2, id: 1, tail: name("pro file")), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.groupBinding, encryption(1), encryption(1), Self.createdAtTlv)
        assertUnsupported(Self.groupBinding, encryption(1), encryption(1), Self.createdAtTlv, unknownTlv)

        // What is checked as each TLV is read stays a broken rule, whatever follows.
        let single = { (id: UInt8) in Self.authBinding(kind: 0, level: 2, id: id) }
        assertInvalid(Self.groupBinding, Self.tlv(0x05, Data([1, 1])), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x05, Data([2])), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x06, Self.u64(0)), unknownTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x06, Self.u64(1 << 53)), unknownTlv)
        assertInvalid(
            Self.tlv(0x02, Data([2, 1]) + AppConnectVector.groupId + Self.u64(1) + Self.u64(1 << 53)),
            Self.createdAtTlv, unknownTlv)
        assertInvalid(single(1), single(2), single(3), single(4), single(5), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.groupBinding, encryption(1), encryption(2), encryption(1), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: Data([3]) + Data("ab".utf8)), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: Data([1, 0xFF])), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.authBinding(kind: 0, level: 2, id: 1, tail: name("profile")), Self.createdAtTlv, unknownTlv)
        assertInvalid(Self.createdAtTlv, Self.groupBinding, unknownTlv)
    }

    func testAppConnectTextAndTimestampEdges() throws {
        let header = { (label: Data) in
            Data([0x02]) + AppConnectVector.appEphemeralPubKey + AppConnectVector.appId + Data([UInt8(label.count)]) + label
        }
        let tail = Self.groupBinding + Self.createdAtTlv
        let name = { (bytes: Data) in Data([UInt8(bytes.count)]) + bytes }

        // A leading BOM stays part of the label.
        let withBom = try AppConnectRequest.decode(header(Data([0xEF, 0xBB, 0xBF]) + Data("Yappr".utf8)) + tail)
        XCTAssertEqual(withBom.label.unicodeScalars.first, "\u{FEFF}")
        // A document type name is ASCII; a BOM in front is not.
        assertInvalid(
            Self.authBinding(kind: 1, level: 2, id: 1, tail: name(Data([0xEF, 0xBB, 0xBF]) + Data("profile".utf8))),
            Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: name(Data([0xFF]))), Self.createdAtTlv)

        // The largest timestamp the reference codec can hold.
        let last = try decodeAppConnect(Self.groupBinding, Self.tlv(0x06, Self.u64((1 << 53) - 1)))
        XCTAssertEqual(last.createdAt, (1 << 53) - 1)
        assertInvalid(
            Self.tlv(0x02, Data([2, 1]) + AppConnectVector.groupId + Self.u64(1) + Self.u64(1 << 53)),
            Self.createdAtTlv)
    }

    func testAppConnectTlvOrderAndCountRules() {
        let hint = Self.tlv(0x01, Data(repeating: 7, count: 32))
        let connection = Self.tlv(0x03, Data(repeating: 7, count: 16))
        let mode = Self.tlv(0x05, Data([1]))

        // Out of order.
        assertInvalid(Self.groupBinding, hint, Self.createdAtTlv)
        assertInvalid(Self.createdAtTlv, Self.groupBinding)
        // A known singleton twice.
        assertInvalid(hint, hint, Self.groupBinding, Self.createdAtTlv)
        assertInvalid(Self.groupBinding, connection, connection, Self.createdAtTlv)
        assertInvalid(Self.groupBinding, mode, mode, Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.createdAtTlv, Self.createdAtTlv)
        // The required ones missing.
        assertInvalid(Self.groupBinding)
        assertInvalid(Self.createdAtTlv)
        // Too many bindings, or the same one twice.
        assertInvalid(
            Self.authBinding(kind: 0, level: 2, id: 1), Self.authBinding(kind: 0, level: 2, id: 2),
            Self.authBinding(kind: 0, level: 2, id: 3), Self.authBinding(kind: 0, level: 2, id: 4),
            Self.authBinding(kind: 0, level: 2, id: 5), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 0, level: 2, id: 1), Self.authBinding(kind: 0, level: 2, id: 1), Self.createdAtTlv)
        let encryption = { (id: UInt8, purpose: UInt8) in Self.tlv(0x04, Data(repeating: id, count: 32) + Data([purpose])) }
        assertInvalid(Self.groupBinding, encryption(1, 1), encryption(1, 2), encryption(2, 1), Self.createdAtTlv)
        assertInvalid(Self.groupBinding, encryption(1, 1), encryption(1, 1), Self.createdAtTlv)
        XCTAssertNoThrow(try decodeAppConnect(Self.groupBinding, encryption(1, 1), encryption(1, 2), Self.createdAtTlv))
    }

    func testAppConnectTlvValueRules() {
        // Wrong lengths of the fixed-size values.
        assertInvalid(Self.tlv(0x01, Data(repeating: 7, count: 31)), Self.groupBinding, Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x03, Data(repeating: 7, count: 17)), Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x04, Data(repeating: 7, count: 32)), Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x06, Data(repeating: 1, count: 7)))
        // Values outside what is defined.
        assertInvalid(Self.groupBinding, Self.tlv(0x04, Data(repeating: 7, count: 32) + Data([3])), Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x05, Data([2])), Self.createdAtTlv)
        assertInvalid(Self.groupBinding, Self.tlv(0x06, Self.u64(0)))
        assertInvalid(Self.groupBinding, Self.tlv(0x06, Self.u64(1 << 53)))
        // A TLV running past the end, and a lone type byte.
        assertInvalid(Self.groupBinding, Self.createdAtTlv.dropLast())
        assertInvalid(Self.groupBinding, Self.createdAtTlv, Data([0x07]))
    }

    func testAppConnectAuthBindingRules() throws {
        let name = { (text: String) in Data([UInt8(text.utf8.count)]) + Data(text.utf8) }

        // CRITICAL only on a contract group; nothing but CRITICAL and HIGH.
        XCTAssertNoThrow(try decodeAppConnect(Self.authBinding(kind: 2, level: 2, id: 1), Self.createdAtTlv))
        assertInvalid(Self.authBinding(kind: 0, level: 1, id: 1), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 1, id: 1, tail: name("profile")), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 2, level: 0, id: 1), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 2, level: 3, id: 1), Self.createdAtTlv)
        // A contract group always carries a budget; the others need not.
        assertInvalid(Self.authBinding(kind: 2, level: 1, id: 1, budget: 0), Self.createdAtTlv)
        let unlimited = try decodeAppConnect(Self.authBinding(kind: 0, level: 2, id: 1, budget: 0), Self.createdAtTlv)
        XCTAssertNil(unlimited.authBindings[0].totalBudget)
        // The name belongs to documentType, and only there.
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: Data([0])), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: Data([3]) + Data("ab".utf8)), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: name("pro file")), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 1, level: 2, id: 1, tail: name(String(repeating: "a", count: 65))), Self.createdAtTlv)
        assertInvalid(Self.authBinding(kind: 0, level: 2, id: 1, tail: name("profile")), Self.createdAtTlv)
        // Two types of one contract are two bindings.
        let two = try decodeAppConnect(
            Self.authBinding(kind: 1, level: 2, id: 1, tail: name("a")),
            Self.authBinding(kind: 1, level: 2, id: 1, tail: name("b")), Self.createdAtTlv)
        XCTAssertEqual(two.authBindings.map(\.documentTypeName), ["a", "b"])
        // Truncated.
        assertInvalid(Self.tlv(0x02, Data([0, 2]) + Data(repeating: 1, count: 32)), Self.createdAtTlv)
    }

    func testAppConnectHeaderRules() {
        let tail = Self.groupBinding + Self.createdAtTlv
        let key = AppConnectVector.appEphemeralPubKey
        let header = { (key: Data, label: Data) -> Data in
            var data = Data([0x02])
            data.append(key)
            data.append(AppConnectVector.appId)
            data.append(UInt8(label.count))
            data.append(label)
            return data
        }
        let decode = { (data: Data) in try AppConnectRequest.decode(data) }
        let offCurveKey: Data = Data([0x02]) + Data(repeating: 0xFF, count: 32)
        let overrunningLabel: Data = header(key, Data()).dropLast() + Data([5]) + Data("ab".utf8)

        XCTAssertNoThrow(try decode(header(key, Data("Ünï".utf8)) + tail))
        let invalidBodies: [Data] = [
            Data(),
            Data(header(key, Data()).dropLast()),
            // Not a point on the curve.
            header(offCurveKey, Data()) + tail,
            // A label over 64 bytes, one running past the end, and malformed UTF-8.
            header(key, Data(repeating: 0x41, count: 65)) + tail,
            overrunningLabel,
            header(key, Data([0xC3, 0x28])) + tail,
            // Overlong and surrogate encodings are not UTF-8.
            header(key, Data([0xC0, 0xAF])) + tail,
            header(key, Data([0xED, 0xA0, 0x80])) + tail,
        ]
        for (index, body) in invalidBodies.enumerated() {
            XCTAssertThrowsError(try decode(body), "body \(index)") { error in
                guard case .invalid = error as? AppConnectRequestError else { return XCTFail("body \(index): \(error)") }
            }
        }
        // Characters a label could disguise itself with.
        for forbidden in ["a\u{0}b", "a\nb", "a\u{7F}b", "a\u{85}b", "a\u{202E}b", "a\u{200F}b", "a\u{2066}b", "a\u{061C}b"] {
            XCTAssertThrowsError(try decode(header(key, Data(forbidden.utf8)) + tail), forbidden) { error in
                XCTAssertEqual(
                    error as? AppConnectRequestError,
                    .invalid("label contains control or bidirectional formatting characters"))
            }
        }
    }

    func testAppConnectRequestAge() throws {
        let request = try AppConnectRequest.decode(AppConnectVector.requestBytes)
        let created = AppConnectVector.createdAt
        let minute: UInt64 = 60 * 1000

        for now in [created, created + 10 * minute, created - 2 * minute] {
            XCTAssertEqual(request.age(blockTimeMs: now, deviceNowMs: now), .fresh, "\(now)")
        }
        let late = created + 10 * minute + 1
        XCTAssertEqual(request.age(blockTimeMs: late, deviceNowMs: late), .stale)
        let early = created - 2 * minute - 1
        XCTAssertEqual(request.age(blockTimeMs: early, deviceNowMs: early), .future)
    }

    /// The wallet's clock decides, per the DIP; a lagging block time never
    /// makes a request future, and a block time later than the phone's clock
    /// still makes it stale.
    func testAppConnectRequestAgeIsJudgedByTheWalletsClock() throws {
        let request = try AppConnectRequest.decode(AppConnectVector.requestBytes)
        let created = AppConnectVector.createdAt
        let minute: UInt64 = 60 * 1000

        let lagging = created - 5 * minute
        XCTAssertEqual(request.age(blockTimeMs: lagging, deviceNowMs: created), .fresh)
        XCTAssertEqual(request.age(blockTimeMs: lagging, deviceNowMs: created - 2 * minute - 1), .future)
        XCTAssertEqual(request.age(blockTimeMs: lagging, deviceNowMs: created + 10 * minute + 1), .stale)
        XCTAssertEqual(request.age(blockTimeMs: created + 10 * minute + 1, deviceNowMs: created), .stale)
        XCTAssertEqual(request.age(blockTimeMs: created, deviceNowMs: created - 2 * minute - 1), .future)
    }

    /// Without a proved block time the age is not judged: not fresh, and not
    /// stale or future either, so the wallet can offer to try again.
    func testAppConnectRequestAgeIsUncheckableWithoutABlockTime() throws {
        let request = try AppConnectRequest.decode(AppConnectVector.requestBytes)
        XCTAssertEqual(request.age(blockTimeMs: nil, deviceNowMs: AppConnectVector.createdAt), .uncheckable)
    }
}

// MARK: - dashpay://connect carrier

extension DashConnectUriTests {
    /// The DIP's "Request Vector": the devnet request as a `connect` URI, with its return link.
    static let connectVectorUri = "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62"
    private static let connectVectorCallback = "https://yap.pr/connect?r=d77dc0da9df83a47755a15c42c5d9db9d7a7fd62"

    /// The vector's `r`, and the URI with everything else as the DIP writes it.
    private static var connectVectorR: String {
        connectVectorUri.components(separatedBy: "&r=")[1].components(separatedBy: "&cb=")[0]
    }

    private static func connectUri(r: String, query: String = "v=2&n=d") -> String {
        "dashpay://connect?\(query)&r=\(r)"
    }

    private func assertConnectInvalid(_ uri: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(uri), file: file, line: line) { error in
            guard case .invalid = error as? AppConnectRequestError else {
                return XCTFail("expected invalid, got \(error)", file: file, line: line)
            }
        }
    }

    func testTheDipConnectVectorDecodesToTheVectorBody() throws {
        let parsed = try DashConnectUri.parseConnectRequest(Self.connectVectorUri)

        XCTAssertEqual(DashConnectUri.base64URLDecode(Self.connectVectorR), AppConnectVector.requestBytes)
        XCTAssertEqual(parsed.request, try AppConnectRequest.decode(AppConnectVector.requestBytes))
        XCTAssertEqual(parsed.network, .devnet)
        XCTAssertEqual(parsed.callback?.absoluteString, Self.connectVectorCallback)
    }

    func testConnectUriIsRecognisedAndOthersAreNot() {
        XCTAssertTrue(DashConnectUri.isConnectUri(Self.connectVectorUri))
        XCTAssertFalse(DashConnectUri.isConnectUri("dashpay://invite?assetlocktx=00"))
        XCTAssertFalse(DashConnectUri.isConnectUri("dashpay://connection?v=2"))
        XCTAssertFalse(DashConnectUri.isConnectUri("dashpay:connect?v=2"))
        XCTAssertTrue(DashConnectUri.isConnectUri(AppConnectVector.requestUri))
        XCTAssertFalse(DashConnectUri.isConnectUri("https://connect/"))
        XCTAssertFalse(DashConnectUri.isConnectUri(""))
    }

    func testSchemeAndHostAreComparedCaseInsensitively() throws {
        let expected = try DashConnectUri.parseConnectRequest(Self.connectVectorUri)
        let rest = String(Self.connectVectorUri.dropFirst("dashpay://connect".count))
        for prefix in ["DASHPAY://CONNECT", "DashPay://Connect", "dashpay://CONNECT", "DASHPAY://connect"] {
            XCTAssertTrue(DashConnectUri.isConnectUri(prefix + rest), prefix)
            XCTAssertEqual(try DashConnectUri.parseConnectRequest(prefix + rest), expected, prefix)
        }
    }

    func testPathIsEmptyOrASingleSlash() throws {
        let rest = String(Self.connectVectorUri.dropFirst("dashpay://connect".count))
        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest("dashpay://connect/" + rest))
        for path in ["//", "/x", "/connect", "/ "] {
            assertConnectInvalid("dashpay://connect" + path + rest)
        }
    }

    func testUserinfoPortAndFragmentAreRefused() {
        let rest = String(Self.connectVectorUri.dropFirst("dashpay://connect".count))
        assertConnectInvalid("dashpay://user@connect" + rest)
        assertConnectInvalid("dashpay://user:pw@connect" + rest)
        assertConnectInvalid("dashpay://connect:80" + rest)
        assertConnectInvalid("dashpay://connect:" + rest)
        assertConnectInvalid(Self.connectVectorUri + "#frag")
        assertConnectInvalid(Self.connectVectorUri + "#")
        assertConnectInvalid(Self.connectVectorUri.replacingOccurrences(of: "&n=d", with: "&n=d#x"))
        // A userinfo or port is still a connect link, so it is refused here and not shown as another link.
        XCTAssertTrue(DashConnectUri.isConnectUri("dashpay://user@connect" + rest))
        XCTAssertTrue(DashConnectUri.isConnectUri("dashpay://connect:80" + rest))
        XCTAssertFalse(DashConnectUri.isUnsupportedDashpayVerb("dashpay://connect:80" + rest))
    }

    func testVersionMustBeExactlyTwo() {
        let r = Self.connectVectorR
        for query in ["n=d", "v=1&n=d", "v=3&n=d", "v=22&n=d", "v=&n=d", "v=02&n=d"] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(Self.connectUri(r: r, query: query)), query) { error in
                guard case .unsupported = error as? AppConnectRequestError else {
                    return XCTFail("expected unsupported, got \(error)")
                }
            }
        }
        // Form-decoded first.
        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest(Self.connectUri(r: r, query: "%76=%32&n=d")))
    }

    func testNetworkMustBeKnown() throws {
        let r = Self.connectVectorR
        for query in ["v=2", "v=2&n=", "v=2&n=x", "v=2&n=mt", "v=2&n=D"] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(Self.connectUri(r: r, query: query)), query) { error in
                XCTAssertEqual(error as? AppConnectRequestError, .invalid("unknown network"), query)
            }
        }
        // The connect URI carries a request for every network.
        let networks: [(String, DashConnectNetwork)] = [("m", .mainnet), ("t", .testnet), ("d", .devnet)]
        for (code, network) in networks {
            XCTAssertEqual(try DashConnectUri.parseConnectRequest(Self.connectUri(r: r, query: "v=2&n=\(code)")).network, network)
        }
    }

    func testARepeatedKnownParameterIsInvalidAndUnknownOnesAreIgnored() throws {
        let uri = Self.connectVectorUri
        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest(uri + "&x=1&x=2&exp=5"))
        let cb = "&cb=https%3A%2F%2Fyap.pr%2F"
        for repeated in ["&v=2", "&n=d", "&r=" + Self.connectVectorR, cb, "&%72=" + Self.connectVectorR] {
            assertConnectInvalid(uri + repeated)
        }
        // Any order is accepted.
        let reordered = "dashpay://connect?cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62&r=\(Self.connectVectorR)&n=d&v=2"
        XCTAssertEqual(try DashConnectUri.parseConnectRequest(reordered), try DashConnectUri.parseConnectRequest(uri))
    }

    func testTheRequestIsRequired() {
        assertConnectInvalid("dashpay://connect?v=2&n=d")
        assertConnectInvalid("dashpay://connect?v=2&n=d&r=")
        assertConnectInvalid("dashpay://connect")
        assertConnectInvalid("dashpay://connect/")
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest("dashpay://connect?")) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .unsupported("URI version (none)"))
        }
    }

    func testTheRequestMustBeCanonicalBase64URL() {
        let r = Self.connectVectorR
        XCTAssertEqual(r.count % 4, 2)
        let pad = String(repeating: "=", count: 2)
        let cases: [String: String] = [
            "padding": r + pad,
            "plus": "+" + String(r.dropFirst()),
            "plus as space": String(r.dropFirst(2)) + "+A",
            "slash": "/" + String(r.dropFirst()),
            "outside the alphabet": "!" + String(r.dropFirst()),
            "space": String(r.dropFirst()) + " ",
            "non-ASCII": "\u{e9}" + String(r.dropFirst()),
            "length 1 mod 4": String(r.dropLast()),
            "non-zero trailing bits": String(r.dropLast()) + "B",
        ]
        for (name, bad) in cases {
            assertConnectInvalid(Self.connectUri(r: bad))
            XCTAssertNil(DashConnectUri.base64URLDecode(bad), name)
        }
        // The canonical form of the same value decodes.
        XCTAssertNotNil(DashConnectUri.base64URLDecode(r))
    }

    func testBase64URLDecoderMatchesRfc4648AndIsStrict() {
        let text = { (string: String) in DashConnectUri.base64URLDecode(string).map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(DashConnectUri.base64URLDecode(""), Data())
        XCTAssertEqual(text("Zg"), "f")
        XCTAssertEqual(text("Zm8"), "fo")
        XCTAssertEqual(text("Zm9v"), "foo")
        XCTAssertEqual(text("Zm9vYg"), "foob")
        XCTAssertEqual(text("Zm9vYmE"), "fooba")
        XCTAssertEqual(text("Zm9vYmFy"), "foobar")
        // The URL-safe alphabet: `-` is 62 and `_` is 63.
        XCTAssertEqual(DashConnectUri.base64URLDecode("-_8"), Data([0xfb, 0xff]))
        XCTAssertEqual(DashConnectUri.base64URLDecode("-_-_"), Data([0xfb, 0xff, 0xbf]))

        for bad in ["Zg==", "Zm8=", "Z", "Zm9vY", "Zh", "Zm9", "Zm9vYh", "Zm+/", "Zm/+", "+_8", "Zm 8", "Zm8\n", "Zm\u{0}8", "Z\u{e9}", "\u{ff21}\u{ff21}"] {
            XCTAssertNil(DashConnectUri.base64URLDecode(bad), bad)
        }
        // Every byte string has exactly one encoding: the decoder agrees with the encoder for a spread of lengths.
        for length in 0 ... 40 {
            let data = Data((0 ..< length).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) })
            let encoded = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            XCTAssertEqual(DashConnectUri.base64URLDecode(encoded), data, "length \(length)")
        }
    }

    func testTheRequestLimits() throws {
        // 1,366 characters is 1,024 bytes; the body decoder then refuses a body of zeros.
        let atTheLimit = String(repeating: "A", count: 1366)
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(Self.connectUri(r: atTheLimit))) { error in
            XCTAssertNotEqual(error as? AppConnectRequestError, .invalid("request is too long"))
        }
        for count in [1367, 1368, 2000] {
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(Self.connectUri(r: String(repeating: "A", count: count)))) { error in
                XCTAssertEqual(error as? AppConnectRequestError, .invalid("request is too long"), "\(count)")
            }
        }
        // Too long is reported before the alphabet is looked at.
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(Self.connectUri(r: String(repeating: "!", count: 1367)))) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("request is too long"))
        }
    }

    func testTheWholeUriIsLimitedTo4096BytesBeforeDecoding() throws {
        let base = Self.connectVectorUri
        // Exactly 4,096 bytes is read; one more is not.
        let filler = "&x=" + String(repeating: "a", count: 4096 - base.utf8.count - 3)
        XCTAssertEqual((base + filler).utf8.count, 4096)
        XCTAssertNoThrow(try DashConnectUri.parseConnectRequest(base + filler))
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(base + filler + "a")) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("URI is too long"))
        }
        // Bytes, not characters, and before anything else is read: a bad `v` is not what is reported.
        let multibyte = "dashpay://connect?v=9&x=" + String(repeating: "\u{20ac}", count: 1366)
        XCTAssertGreaterThan(multibyte.utf8.count, 4096)
        XCTAssertLessThan(multibyte.count, 4096)
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(multibyte)) { error in
            XCTAssertEqual(error as? AppConnectRequestError, .invalid("URI is too long"))
        }
    }

    func testTheReturnLinkKeepsItsRules() throws {
        let uri = Self.connectUri(r: Self.connectVectorR)
        XCTAssertNil(try DashConnectUri.parseConnectRequest(uri).callback)
        for callback in ["http%3A%2F%2Fyap.pr%2F", "https%3A%2F%2Fuser%40yap.pr%2F", "yap.pr%2Fconnect",
                         "https%3A%2F%2F1.2.3.4%2F", "https%3A%2F%2FYAP.PR%2F"] {
            assertConnectInvalid(uri + "&cb=" + callback)
        }
        XCTAssertEqual(try DashConnectUri.parseConnectRequest(uri + "&cb=https%3A%2F%2Fyap.pr%3A8443%2Fa").callback?.port, 8443)
    }

    func testUnknownVerbsAreNamedAsNeedingANewerWallet() {
        for uri in ["dashpay://future?v=2&n=t&exp=1&st=AAAA", "DASHPAY://FUTURE?v=2", "dashpay://future", "dashpay://future/",
                    "dashpay://x@future?v=2", "dashpay://signs?v=2"] {
            XCTAssertTrue(DashConnectUri.isUnsupportedDashpayVerb(uri), uri)
            XCTAssertFalse(DashConnectUri.isConnectUri(uri), uri)
        }
        // Verbs the wallet reads elsewhere, links of another shape, and other schemes.
        for uri in [Self.connectVectorUri, "dashpay://sign?v=2", "DASHPAY://SIGN", "dashpay://invite?assetlocktx=00", "DashPay://Invite?x=1", "dashpay://user?id=1",
                    "dashpay://", "dashpay:sign", "dash://sign", "https://sign/", "dash-key:abc?n=t&v=2", "dash-st:abc?n=t&v=1", ""] {
            XCTAssertFalse(DashConnectUri.isUnsupportedDashpayVerb(uri), uri)
        }
    }

    func testDeepLinkRoutingTakesConnectAndLeavesInvitationsAlone() throws {
        let connect = try XCTUnwrap(URL(string: Self.connectVectorUri))
        XCTAssertEqual(DashConnectDeepLink.uri(from: connect), Self.connectVectorUri)
        XCTAssertTrue(DashConnectDeepLink.canHandle(connect))
        XCTAssertTrue(DashConnectDeepLink.canHandle(try XCTUnwrap(URL(string: "DASHPAY://CONNECT?v=2"))))

        // An invitation is not a connect link, and is not an unknown verb either.
        for invite in ["dashpay://invite?assetlocktx=00&pk=1", "DashPay://INVITE?x=1"] {
            let url = try XCTUnwrap(URL(string: invite))
            XCTAssertNil(DashConnectDeepLink.uri(from: url), invite)
            XCTAssertFalse(DashConnectDeepLink.canHandle(url), invite)
            XCTAssertFalse(DashConnectDeepLink.isUnsupportedDashpayVerb(url), invite)
        }
        let future = try XCTUnwrap(URL(string: "dashpay://future?v=2&n=t"))
        XCTAssertNil(DashConnectDeepLink.uri(from: future))
        XCTAssertTrue(DashConnectDeepLink.isUnsupportedDashpayVerb(future))

        XCTAssertFalse(DashConnectDeepLink.canHandle(try XCTUnwrap(URL(string: "dash:XyZ?amount=1"))))
    }

    func testTheUrlParserTurnsAConnectLinkIntoADashConnectActionWithTheLinkUnchanged() throws {
        let connect = try XCTUnwrap(URL(string: Self.connectVectorUri))

        XCTAssertTrue(DWURLParser.canHandle(connect))
        let action = try XCTUnwrap(DWURLParser.action(for: connect) as? DWURLDashConnectAction)
        XCTAssertEqual(action.uri, Self.connectVectorUri)
    }

    func testAnOversizedDashpayUriIsClassifiedFromItsFirstScalars() {
        let tooLarge = AppConnectRequestError.invalid("URI is too long")
        let filler = String(repeating: "a", count: 10_000)

        // A port with no delimiter after it: still a connect link, so the parser's own refusal is what the user sees.
        let connectWithPort = "dashpay://connect:" + String(repeating: "9", count: 10_000)
        XCTAssertTrue(DashConnectUri.isConnectUri(connectWithPort))
        XCTAssertFalse(DashConnectUri.isUnsupportedDashpayVerb(connectWithPort))
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(connectWithPort)) { error in
            XCTAssertEqual(error as? AppConnectRequestError, tooLarge)
        }

        // A long run after the verb makes a different host, and the same under the cap as before it.
        for uri in ["dashpay://" + filler, "dashpay://connect" + filler, "DASHPAY://SIGN" + filler] {
            XCTAssertFalse(DashConnectUri.isConnectUri(uri))
            XCTAssertTrue(DashConnectUri.isUnsupportedDashpayVerb(uri))
            XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(uri)) { error in
                XCTAssertEqual(error as? AppConnectRequestError, tooLarge)
            }
        }

        // Routing reads the same way for a string far past anything a link carries.
        let huge = "dashpay://" + String(repeating: "a", count: 5_000_000)
        XCTAssertFalse(DashConnectUri.isConnectUri(huge))
        XCTAssertTrue(DashConnectUri.isUnsupportedDashpayVerb(huge))
        XCTAssertThrowsError(try DashConnectUri.parseConnectRequest(huge)) { error in
            XCTAssertEqual(error as? AppConnectRequestError, tooLarge)
        }

        // A connect host with a userinfo inside the cap is still read as connect.
        XCTAssertTrue(DashConnectUri.isConnectUri("dashpay://" + String(repeating: "a", count: 200) + "@connect?v=2"))
    }
}
