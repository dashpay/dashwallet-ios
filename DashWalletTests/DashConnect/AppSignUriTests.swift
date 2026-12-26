import XCTest
@testable import dashpay

/// The `sign` object of the App Connect DIP's test vectors
/// (dashpay/dips#181).
enum AppSignVector {
    static let uri = "dashpay://sign?v=2&n=t&exp=1798761600&st=BgAS2oxQJb2pjXqhafyr3Acja8doY0b3bdEAgTf8elodPgEBAQAGAAIDAQHFBuZIasZSgf2HK1a5thFwpH9gBWu5nC4OCm3tTeT4gRBzdWJtaXR0ZWRDaGFydGVyACECe2jHSenyI6QP5yelSMVdiOjgJHQKlpQOizlDkLSzC-JBIFk0kzTsm2ADGAmCzRQ0vulwmk_T7YCVuUbounHIG4eXBaa0zemhTlHtDNm58i9T6cTqFs30oXMMryVhGWNIdokAAAAA&app=64VKCEsdQnHvaKxVobZ2x4u93JJzuWi1SSDFdsCbVR9s&cb=https%3A%2F%2Fyap.pr%2Fmoderation-teams%2F%3Fcontract%3Dsocial"
    static let transition = Data(hex: "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf2561196348768900000000")!
    static let expiresAt: UInt64 = 1798761600
    /// A clock at which the request is valid, as the DIP suggests.
    static let now = Date(timeIntervalSince1970: 1_798_760_000)
    static let appId = "64VKCEsdQnHvaKxVobZ2x4u93JJzuWi1SSDFdsCbVR9s"
    static let callback = URL(string: "https://yap.pr/moderation-teams/?contract=social")!
    static let identityId = "2GbdAouQuca93htg2Vd1baGfTvD5rrHYH9grazrk1s65"
    static let signed = Data(hex: "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf25611963487689000000411f55a42dea6da7ce17a0948ca9c620e194c7fcfc41cac16fead13ee9dd5f74138115b4fd3c1b2d391dfb29fe0a96a276e4bbb8b9b01f807856ce3dc4db2703862f")!
    /// The unsigned transition with one change each, and what a wallet answers.
    static let refusals: [(name: String, transition: String, status: AppConnect.CallbackStatus)] = [
        ("alreadySigned", "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf25611963487689000000411f55a42dea6da7ce17a0948ca9c620e194c7fcfc41cac16fead13ee9dd5f74138115b4fd3c1b2d391dfb29fe0a96a276e4bbb8b9b01f807856ce3dc4db2703862f", .invalid),
        ("leftoverByte", "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf256119634876890000000000", .invalid),
        ("paddedInteger", "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3efb0001010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf2561196348768900000000", .invalid),
        ("truncated", "060012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf25611963487689000000", .invalid),
        ("unknownType", "fa0012da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf2561196348768900000000", .unsupported),
        ("unknownVersion", "067f12da8c5025bda98d7aa169fcabdc07236bc7686346f76dd1008137fc7a5a1d3e01010100060002030101c506e6486ac65281fd872b56b9b61170a47f60056bb99c2e0e0a6ded4de4f881107375626d6974746564436861727465720021027b68c749e9f223a40fe727a548c55d88e8e024740a96940e8b394390b4b30be2412059349334ec9b6003180982cd1434bee9709a4fd3ed8095b946e8ba71c81b879705a6b4cde9a14e51ed0cd9b9f22f53e9c4ea16cdf4a1730caf2561196348768900000000", .unsupported),
    ]
    static let transactionId = Data(hex: "a8c688dd1dbec19609467b54b041ee8f6f32fc47968fab346d630273c7bdde9e")!
}

final class AppSignUriTests: XCTestCase {
    private static let st = "AQID"

    private func uri(
        v: String? = "2", n: String? = "t", exp: String? = "1798761600", st: String? = AppSignUriTests.st, rest: String = ""
    ) -> String {
        let parameters = [v.map { "v=\($0)" }, n.map { "n=\($0)" }, exp.map { "exp=\($0)" }, st.map { "st=\($0)" }]
        return "dashpay://sign?" + parameters.compactMap { $0 }.joined(separator: "&") + rest
    }

    private func assertInvalid(_ uri: String, carrier: AppSignCarrier = .link, line: UInt = #line) {
        XCTAssertThrowsError(try DashConnectUri.parseSignRequest(uri, carrier: carrier), uri.prefix(200).description, line: line) {
            guard case .invalid? = $0 as? AppConnectRequestError else {
                return XCTFail("\($0)", line: line)
            }
        }
    }

    private func assertUnsupported(_ uri: String, line: UInt = #line) {
        XCTAssertThrowsError(try DashConnectUri.parseSignRequest(uri, carrier: .link), uri, line: line) {
            guard case .unsupported? = $0 as? AppConnectRequestError else {
                return XCTFail("\($0)", line: line)
            }
        }
    }

    func testParsesThePublishedRequest() throws {
        for carrier in [AppSignCarrier.link, .scanned] {
            let request = try DashConnectUri.parseSignRequest(AppSignVector.uri, carrier: carrier)
            XCTAssertEqual(request.network, .testnet)
            XCTAssertEqual(request.expiresAt, AppSignVector.expiresAt)
            XCTAssertEqual(request.transition, AppSignVector.transition)
            XCTAssertEqual(request.appId?.toBase58String(), AppSignVector.appId)
            XCTAssertEqual(request.callback, AppSignVector.callback)
        }
    }

    /// What is wrong with them is the SDK's to find: the URI hands their bytes on unchanged.
    func testTheBytesOfTheRefusalVectorsReachTheSdkUnchanged() throws {
        XCTAssertEqual(AppSignVector.refusals.count, 6)
        for refusal in AppSignVector.refusals {
            let transition = try XCTUnwrap(Data(hex: refusal.transition))
            let request = try DashConnectUri.parseSignRequest(uri(st: Self.base64URL(transition)), carrier: .link)
            XCTAssertEqual(request.transition, transition, refusal.name)
            XCTAssertNotEqual(request.transition, AppSignVector.transition, refusal.name)
        }
    }

    func testTheOptionalPartsMayBeLeftOut() throws {
        let request = try DashConnectUri.parseSignRequest(uri(), carrier: .link)
        XCTAssertEqual(request.transition, Data([1, 2, 3]))
        XCTAssertNil(request.appId)
        XCTAssertNil(request.callback)
    }

    func testAnyOrderCaseAndUnknownParametersAreAccepted() throws {
        for uri in ["DashPay://SIGN?st=AQID&exp=1798761600&n=t&v=2", "dashpay://sign/?v=2&n=t&exp=1798761600&st=AQID",
                    uri(rest: "&future=1&future=2"), "dashpay://sign?%76=2&n=t&exp=%31798761600&st=AQID"] {
            XCTAssertEqual(try DashConnectUri.parseSignRequest(uri, carrier: .link).transition, Data([1, 2, 3]), uri)
        }
    }

    func testAnotherVersionIsUnsupported() {
        for version in [nil, "", "1", "3", "02", "2 "] as [String?] {
            assertUnsupported(uri(v: version))
        }
        // The version decides before anything else the request gets wrong.
        assertUnsupported("dashpay://sign?v=3&n=x&st=")
    }

    func testTheShapeOfTheUri() {
        for uri in ["dashpay://sign", "dashpay://sign/", "dashpay://sign:80?v=2", "dashpay://a@sign?v=2",
                    "dashpay://sign/x?v=2", uri() + "#x", "dashpay://connect?v=2"] {
            assertInvalid(uri)
        }
    }

    func testARepeatedKnownParameterIsInvalid() {
        for repeated in ["v=2", "n=t", "exp=1798761600", "st=AQID"] {
            assertInvalid(uri(rest: "&" + repeated))
        }
        assertInvalid(uri(rest: "&%73t=AQID"))
        assertInvalid(uri(rest: "&app=\(AppSignVector.appId)&app=\(AppSignVector.appId)"))
        assertInvalid(uri(rest: "&cb=https%3A%2F%2Fa.b&cb=https%3A%2F%2Fa.b"))
    }

    func testTheNetwork() throws {
        for (code, network) in [("m", DashConnectNetwork.mainnet), ("t", .testnet), ("d", .devnet)] {
            XCTAssertEqual(try DashConnectUri.parseSignRequest(uri(n: code), carrier: .link).network, network)
        }
        for code in [nil, "", "T", "testnet"] as [String?] { assertInvalid(uri(n: code)) }
    }

    func testTheExpiryIsAtMostElevenDigits() throws {
        XCTAssertEqual(try DashConnectUri.parseSignRequest(uri(exp: "99999999999"), carrier: .link).expiresAt, 99_999_999_999)
        for exp in [nil, "", "100000000000", "-1", "1.5", "0x10", "1e9", "\u{0661}", " 1", "%201"] as [String?] {
            assertInvalid(uri(exp: exp))
        }
    }

    func testTheTransitionIsCanonicalBase64url() {
        for st in [nil, "", "A", "AQI=", "AQ+/", "AQJ", "AQI D", "AQID="] as [String?] {
            assertInvalid(uri(st: st))
        }
    }

    func testTheTransitionIsAtMost20480Bytes() throws {
        let longest = Data(repeating: 7, count: 20480)
        XCTAssertEqual(
            try DashConnectUri.parseSignRequest(uri(st: Self.base64URL(longest)), carrier: .link).transition, longest)
        assertInvalid(uri(st: Self.base64URL(longest + [7])))
    }

    func testTheAppIsA32ByteId() throws {
        let zero = String(repeating: "1", count: 32)
        XCTAssertEqual(try DashConnectUri.parseSignRequest(uri(rest: "&app=\(zero)"), carrier: .link).appId, Data(count: 32))
        for app in ["", "abc", String(repeating: "1", count: 33), String(repeating: "z", count: 45), "0" + AppSignVector.appId.dropFirst(),
                    AppSignVector.appId + "1", String(repeating: "1", count: 46)] {
            assertInvalid(uri(rest: "&app=" + app))
        }
    }

    func testTheCallbackKeepsTheRulesOfConnect() {
        for callback in ["http%3A%2F%2Fyap.pr%2F", "https%3A%2F%2Fuser%40yap.pr%2F", "https%3A%2F%2F1.2.3.4%2F", "https%3A%2F%2FYAP.PR%2F", ""] {
            assertInvalid(uri(rest: "&cb=" + callback))
        }
    }

    // MARK: - Size by origin

    func testAScannedUriIsAtMost8KiBAndALinked28KiB() throws {
        for (carrier, limit) in [(AppSignCarrier.scanned, 8192), (.link, 28672)] {
            let start = uri(rest: "&x=")
            let longest = start + String(repeating: "a", count: limit - start.utf8.count)
            XCTAssertEqual(longest.utf8.count, limit)
            XCTAssertNoThrow(try DashConnectUri.parseSignRequest(longest, carrier: carrier))
            assertInvalid(longest + "a", carrier: carrier)
        }
    }

    // MARK: - The device's clock

    func testTheExpiryIsJudgedByTheDevicesClock() throws {
        let request = try DashConnectUri.parseSignRequest(AppSignVector.uri, carrier: .link)
        func validity(_ secondsBefore: TimeInterval) -> AppSignUri.Validity {
            request.validity(at: Date(timeIntervalSince1970: TimeInterval(AppSignVector.expiresAt) - secondsBefore))
        }
        XCTAssertEqual(request.validity(at: AppSignVector.now), .valid)
        XCTAssertEqual(validity(0.5), .valid)
        XCTAssertEqual(validity(0), .expired)
        XCTAssertEqual(validity(-1), .expired)
        XCTAssertEqual(validity(3720), .valid)
        XCTAssertEqual(validity(3721), .tooFarAhead)
    }

    // MARK: - The return link of a refused request

    func testARefusedRequestStillHasItsValidReturnLink() {
        let cb = "&cb=https%3A%2F%2Fyap.pr%2Fa"
        for refused in [uri(v: "3", rest: cb), uri(st: "A", rest: cb), uri(exp: "x", rest: cb), uri(rest: cb + "&app=x")] {
            XCTAssertThrowsError(try DashConnectUri.parseSignRequest(refused, carrier: .link))
            XCTAssertEqual(DashConnectUri.signCallback(of: refused, carrier: .link)?.absoluteString, "https://yap.pr/a")
        }
        for uri in [uri(), uri(rest: "&cb=http%3A%2F%2Fyap.pr"), uri(rest: cb + cb), uri(rest: cb + "#x"), "dashpay://connect?v=2" + cb,
                    uri(rest: cb + "&x=" + String(repeating: "a", count: 28672))] {
            XCTAssertNil(DashConnectUri.signCallback(of: uri, carrier: .link))
        }
    }

    func testTheReturnLinkCarriesTheStatusLast() {
        for (status, value) in [(AppConnect.CallbackStatus.ok, "ok"), (.pending, "pending"), (.declined, "declined"), (.stale, "stale"),
                                (.unsupported, "unsupported"), (.invalid, "invalid"), (.failed, "failed")] {
            XCTAssertEqual(
                AppConnect.callbackURL(AppSignVector.callback, status: status)?.absoluteString,
                "https://yap.pr/moderation-teams/?contract=social&ac=\(value)")
        }
        XCTAssertEqual(
            AppConnect.callbackURL(URL(string: "https://yap.pr/a?ac=ok#top")!, status: .failed)?.absoluteString,
            "https://yap.pr/a?ac=ok&ac=failed#top")
    }

    /// The app reads its own part of the link: what it escaped stays so.
    func testTheReturnLinkKeepsTheAppsQueryAsItIs() throws {
        for (link, expected) in [
            ("https://yap.pr/a?x=a%2Bb+c%20d", "https://yap.pr/a?x=a%2Bb+c%20d&ac=ok"),
            ("https://yap.pr/a?to=%2Fb%3Ac%40d%3F&n=%26%3D%23%25", "https://yap.pr/a?to=%2Fb%3Ac%40d%3F&n=%26%3D%23%25&ac=ok"),
            ("https://yap.pr/a?flag&empty=", "https://yap.pr/a?flag&empty=&ac=ok"),
            ("https://yap.pr/a?", "https://yap.pr/a?ac=ok"), ("https://yap.pr/a%2Fb", "https://yap.pr/a%2Fb?ac=ok"),
        ] {
            XCTAssertEqual(AppConnect.callbackURL(try XCTUnwrap(URL(string: link)), status: .ok)?.absoluteString, expected)
        }
    }

    // MARK: - Routing

    func testLinksAndCodesAreRoutedToDashConnect() throws {
        let link = try XCTUnwrap(URL(string: AppSignVector.uri))
        XCTAssertEqual(DashConnectDeepLink.uri(from: link), AppSignVector.uri)
        XCTAssertEqual(DashConnectDeepLink.uri(from: " \(AppSignVector.uri)\n"), AppSignVector.uri)
        XCTAssertFalse(DashConnectDeepLink.isUnsupportedDashpayVerb(link))
        XCTAssertTrue(DWURLParser.canHandle(link))
        XCTAssertEqual((DWURLParser.action(for: link) as? DWURLDashConnectAction)?.uri, AppSignVector.uri)
        XCTAssertTrue(DashConnectUri.isSignUri(AppSignVector.uri))
        XCTAssertFalse(DashConnectUri.isConnectUri(AppSignVector.uri))
        XCTAssertFalse(DashConnectUri.isSignUri("dashpay://connect?v=2"))
    }

    // MARK: - Text from a request

    func testCharactersThatHideOrReorderTextAreWrittenOut() {
        XCTAssertEqual(AppSignText.escaped("pay\u{202E}elpoep\u{2069}\u{0}\n\u{200B}\u{2028}é 漢 🙂"),
                       "pay\\u{202e}elpoep\\u{2069}\\u{0}\\u{a}\\u{200b}\\u{2028}é 漢 🙂")
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
