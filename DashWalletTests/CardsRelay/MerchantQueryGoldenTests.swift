//
//  MerchantQueryGoldenTests.swift
//  DashWalletTests
//

import CoreLocation
import MapKit
import XCTest
@testable import dashpay

/// Characterization of `MerchantDAO`'s merchant queries on develop's rules (AC-11): the ordered merchant ids
/// of every «Pay with Dash» / CTX / PiggyCards filter combination, with PiggyCards restricted on and off,
/// in every segment, over synthetic explore data. These literals must not change when CardsRelay is added,
/// apart from the named differences below. The restricted lists are develop's for its reachable state, where a
/// hidden PiggyCards option was always checked.
final class MerchantQueryGoldenTests: XCTestCase {
    private var fixture: ExploreFixtureDatabase!
    private var dao: MerchantDAO!
    /// Read by the DAO through its injected snapshot source, never from UserDefaults or `WalletEnvironment`:
    /// the host app's geo check writes that key on launch and would race the test.
    private var restricted = false
    private var network: WalletEnvironment.NetworkKind = .testnet

    // The differences AC-11 allows. AC-10's is asserted below (devnet); AC-02's on testnet and mainnet.

    /// AC-02: with «Pay with Dash» and «CardsRelay gift card» both unchecked, a CardsRelay-only merchant is hidden.
    /// Today it still shows for the CTX + PiggyCards filter, which applies no provider restriction.
    static let ac02HiddenWhenDashAndCardsRelayUnchecked: Set<String> = ["cr-only"]

    /// ADR-0109 «Filter»: the subset clause lists the checked options, so with CTX + PiggyCards checked, CardsRelay and
    /// «Pay with Dash» unchecked, a merchant that lists none of them (no provider row, an unknown provider text) is
    /// not shown either. Develop applied no provider restriction for that pair.
    static let adr0109HiddenWhenNoCheckedProviderListed: Set<String> = ["no-provider", "unknown-provider"]

    /// MO-1183: a gift card merchant with no active entry is not listed under any filter. Develop listed it.
    static let mo1183HiddenWithoutAnActiveEntry: Set<String> = ["ctx-disabled"]

    /// ADR-0109 «Filter» (owner, 2026-12-19): where PiggyCards is restricted it has no filter option, so a filter
    /// naming it reads as the same filter without it. Develop kept a hidden, always-checked PiggyCards option, so the
    /// recorded restricted lists are develop's for that state; where the new rule gives another list, the list is
    /// named here, keyed «network/segment/combination», and asserted instead of the recording.
    /// On devnet CTX is the only option there, so checking it checks every option and lists every gift card merchant,
    /// a merchant with no provider row or an unknown provider text included (AC-02's «all provider options»).
    static let adr0109RestrictedOfferedOnly: [String: [String]] = [
        "devnet/onlineOnly/ctx": ["ctx-only", "no-provider", "unknown-provider"],
        "devnet/onlineAndBoth/ctx": [
            "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "no-provider", "unknown-provider",
        ],
        "devnet/all/ctx": ["ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy"],
    ]

    /// ADR-0109 «Filter», AC-02: where PiggyCards is restricted, a filter naming it lists the merchants of the same
    /// filter without it, and a filter left with no option lists those of «Pay with Dash». Literal, so the test does not
    /// read the rule from the code it checks.
    static let readsAsWhenRestricted: [String: String] = [
        "piggy": "dash",
        "dash+piggy": "dash",
        "ctx+piggy": "ctx",
        "dash+ctx+piggy": "dash+ctx",
        "piggy+cr": "cr",
        "ctx+piggy+cr": "ctx+cr",
        "dash+ctx+piggy+cr": "dash+ctx+cr",
    ]

    /// AC-10 (ADR-0109 «Visibility»): mainnet hides a gift card merchant whose provider rows all name a known
    /// provider that is not offered. No provider row and an unknown provider text stay as today; a disabled entry is
    /// `mo1183HiddenWithoutAnActiveEntry`.
    static let ac10HiddenOnMainnet: Set<String> = ["cr-only"]

    /// AC-10 with PiggyCards restricted: PiggyCards is not offered either, so PiggyCards + CardsRelay is hidden too
    /// (`piggy-only` is already hidden there today).
    static let ac10HiddenOnDevnetRestricted: Set<String> = ["cr-only", "piggy-cr"]

    override func setUpWithError() throws {
        try super.setUpWithError()
        fixture = try ExploreFixtureDatabase()
        try addFixtures()
        dao = MerchantDAO(dbConnection: fixture.connection, offeredProviders: { [unowned self] in
            OfferedGiftCardProviders(network: network, piggyCardsRestricted: restricted)
        })
    }

    override func tearDownWithError() throws {
        fixture.remove()
        fixture = nil
        dao = nil
        try super.tearDownWithError()
    }

    // MARK: Tests

    /// A filter applied with PiggyCards alone, before a region restriction was found: it now reads as «Pay with Dash»,
    /// as unchecking the last option does (AC-02), never as an empty list.
    func testAFilterOfOnlyARestrictedProviderReadsAsPayWithDash() throws {
        restricted = true
        for network in [WalletEnvironment.NetworkKind.testnet, .mainnet] {
            self.network = network
            for segment in [Segment.onlineAndBoth, .all] {
                XCTAssertEqual(try merchantIds(segment: segment, filter: [.piggyCards]),
                               try merchantIds(segment: segment, filter: [.dash]), "\(network)/\(segment)")
                XCTAssertEqual(try merchantIds(segment: segment, filter: [.piggyCards]), ["dash-only"])
            }
        }
    }

    func testOnlineOnlyWithPiggyCardsAllowed() throws {
        try assertGolden(segment: .onlineOnly, restricted: false)
    }

    func testOnlineOnlyWithPiggyCardsRestricted() throws {
        try assertGolden(segment: .onlineOnly, restricted: true)
    }

    func testOnlineAndBothWithPiggyCardsAllowed() throws {
        try assertGolden(segment: .onlineAndBoth, restricted: false)
    }

    func testOnlineAndBothWithPiggyCardsRestricted() throws {
        try assertGolden(segment: .onlineAndBoth, restricted: true)
    }

    func testNearbyWithPiggyCardsAllowed() throws {
        try assertGolden(segment: .nearby, restricted: false)
    }

    func testNearbyWithPiggyCardsRestricted() throws {
        try assertGolden(segment: .nearby, restricted: true)
    }

    func testAllWithPiggyCardsAllowed() throws {
        try assertGolden(segment: .all, restricted: false)
    }

    func testAllWithPiggyCardsRestricted() throws {
        try assertGolden(segment: .all, restricted: true)
    }

    // MARK: Fixtures

    private func addFixtures() throws {
        // Physical and mixed merchants sit inside `nearbyBounds`; online ones have no coordinates.
        typealias Row = ExploreFixtureDatabase.MerchantRow
        func merchant(_ id: String, type: String, redeemType: String? = nil,
                      paymentMethod: String = "gift card") -> Row {
            let physical = type != "online"
            return .init(merchantId: id, name: id, paymentMethod: paymentMethod, type: type, redeemType: redeemType,
                         latitude: physical ? 40.0 : nil, longitude: physical ? -74.0 : nil)
        }

        let merchants: [Row] = [
            merchant("ctx-only", type: "online"),
            merchant("piggy-only", type: "online"),
            merchant("ctx-piggy", type: "both"),
            merchant("cr-only", type: "online"),
            merchant("ctx-cr", type: "both"),
            merchant("piggy-cr", type: "physical"),
            merchant("dash-only", type: "both", paymentMethod: "dash"),
            merchant("no-provider", type: "online"),
            merchant("unknown-provider", type: "online"),
            merchant("url-redeemed", type: "online", redeemType: "url"),
            merchant("ctx-disabled", type: "both"),
        ]
        for row in merchants {
            try fixture.add(row)
        }

        typealias Provider = ExploreFixtureDatabase.ProviderRow
        let providers: [Provider] = [
            .init(merchantId: "ctx-only", provider: "CTX", savingsBasisPoints: 500),
            .init(merchantId: "piggy-only", provider: "PiggyCards", savingsBasisPoints: 300),
            .init(merchantId: "ctx-piggy", provider: "CTX", savingsBasisPoints: 500),
            .init(merchantId: "ctx-piggy", provider: "PiggyCards", savingsBasisPoints: 300),
            .init(merchantId: "cr-only", provider: "CardsRelay", savingsBasisPoints: 400),
            .init(merchantId: "ctx-cr", provider: "CTX", savingsBasisPoints: 500),
            .init(merchantId: "ctx-cr", provider: "CardsRelay", savingsBasisPoints: 400),
            .init(merchantId: "piggy-cr", provider: "PiggyCards", savingsBasisPoints: 300),
            .init(merchantId: "piggy-cr", provider: "CardsRelay", savingsBasisPoints: 400),
            .init(merchantId: "unknown-provider", provider: "SomeoneElse", savingsBasisPoints: 100),
            .init(merchantId: "url-redeemed", provider: "CTX", savingsBasisPoints: 500),
            .init(merchantId: "ctx-disabled", provider: "CTX", savingsBasisPoints: 500, active: false),
        ]
        for provider in providers {
            try fixture.add(provider)
        }
    }

    // MARK: Driving the DAO

    private enum Segment: String {
        case onlineOnly, onlineAndBoth, nearby, all
    }

    private typealias Option = PointOfUseListFilters.SpendingOptions

    /// About two degrees around (40, -74), where every physical fixture location sits.
    private static let nearbyBounds: ExploreMapBounds = {
        let topLeft = MKMapPoint(CLLocationCoordinate2D(latitude: 41, longitude: -75))
        let bottomRight = MKMapPoint(CLLocationCoordinate2D(latitude: 39, longitude: -73))
        let size = MKMapSize(width: bottomRight.x - topLeft.x, height: bottomRight.y - topLeft.y)
        return ExploreMapBounds(rect: MKMapRect(origin: topLeft, size: size))
    }()

    // Not wrapped in `PIGGYCARDS_ENABLED`: the test target does not define it, and the `dashpay` host app
    // these tests import is built with it in every configuration.
    private static let filterCombinations: [(String, [Option]?)] = [
        ("nil", nil),
        ("none", []),
        ("dash", [.dash]),
        ("ctx", [.ctx]),
        ("piggy", [.piggyCards]),
        ("dash+ctx", [.dash, .ctx]),
        ("dash+piggy", [.dash, .piggyCards]),
        ("ctx+piggy", [.ctx, .piggyCards]),
        ("dash+ctx+piggy", [.dash, .ctx, .piggyCards]),
    ]

    private func merchantIds(segment: Segment, filter: [Option]?) throws -> [String] {
        let done = expectation(description: "merchant query")
        var result: Swift.Result<PaginationResult<ExplorePointOfUse>, Error>?
        let completion: (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void = {
            result = $0
            done.fulfill()
        }

        switch segment {
        case .onlineOnly:
            dao.onlineMerchants(query: nil, onlineOnly: true, userPoint: nil, sortBy: nil, paymentMethods: filter,
                                denominationType: nil, completion: completion)
        case .onlineAndBoth:
            dao.onlineMerchants(query: nil, onlineOnly: false, userPoint: nil, sortBy: nil, paymentMethods: filter,
                                denominationType: nil, completion: completion)
        case .nearby:
            dao.nearbyMerchants(by: nil, in: Self.nearbyBounds, userPoint: nil, paymentMethods: filter, sortBy: nil,
                                territory: nil, denominationType: nil, completion: completion)
        case .all:
            dao.allMerchants(by: nil, in: nil, userPoint: nil, paymentMethods: filter, sortBy: nil,
                             territory: nil, denominationType: nil, completion: completion)
        }

        wait(for: [done], timeout: 10)
        let page = try XCTUnwrap(result).get()
        return page.items.compactMap { $0.merchant?.merchantId }
    }

    /// Testnet and mainnet: every recorded literal as is (develop's rules; CardsRelay is offered there). Devnet: the
    /// recorded
    /// list minus AC-10's hidden ids, order otherwise preserved.
    private func assertGolden(segment: Segment, restricted: Bool) throws {
        self.restricted = restricted

        for network in [WalletEnvironment.NetworkKind.testnet, .mainnet, .devnet] {
            self.network = network
            let hidden: Set<String>
            switch network {
            case .testnet, .mainnet:
                hidden = []
            case .devnet:
                hidden = restricted ? Self.ac10HiddenOnDevnetRestricted : Self.ac10HiddenOnDevnet
            }

            var expectedHere: [String: [String]] = [:]
            for (name, _) in Self.filterCombinations where !(restricted && Self.readsAsWhenRestricted[name] != nil) {
                let key = "\(restricted ? "restricted" : "allowed")/\(segment.rawValue)/\(name)"
                let recorded = try XCTUnwrap(Self.expected[key], key)
                var hiddenHere = hidden
                if network != .devnet, name == "ctx+piggy" {
                    // «Pay with Dash» and CardsRelay unchecked: a subset of the three provider options.
                    hiddenHere.formUnion(Self.ac02HiddenWhenDashAndCardsRelayUnchecked)
                    hiddenHere.formUnion(Self.adr0109HiddenWhenNoCheckedProviderListed)
                }
                if restricted, let named = Self.adr0109RestrictedOfferedOnly["\(network)/\(segment.rawValue)/\(name)"] {
                    expectedHere[name] = named   // ADR-0109, offered options only
                } else {
                    expectedHere[name] = recorded.filter { !hiddenHere.contains($0) }
                }
                expectedHere[name]?.removeAll { Self.mo1183HiddenWithoutAnActiveEntry.contains($0) }
            }
            // MO-1183: «Pay with Dash» and providers list the union of the two, in the «nil» order. Develop listed
            // every gift card merchant for any provider subset, so its recorded «dash+…» lists no longer apply.
            for (name, _) in Self.filterCombinations where name.hasPrefix("dash+") {
                guard let all = expectedHere["nil"], let dash = expectedHere["dash"],
                      let providers = expectedHere[String(name.dropFirst("dash+".count))] else { continue }
                expectedHere[name] = all.filter { dash.contains($0) || providers.contains($0) }
            }
            for (name, filter) in Self.filterCombinations {
                let key = "\(restricted ? "restricted" : "allowed")/\(segment.rawValue)/\(name)"
                let readsAs = restricted ? Self.readsAsWhenRestricted[name] ?? name : name
                let expectedIds = try XCTUnwrap(expectedHere[readsAs], "\(network)/\(key) reads as \(readsAs)")
                XCTAssertEqual(try merchantIds(segment: segment, filter: filter), expectedIds,
                               "\(network)/\(key) (reads as \(readsAs))")
            }
        }

        // Testnet and mainnet combinations that include CardsRelay: not recorded on develop. Each list is the recorded
        // «nil» list (develop's order) narrowed to the merchants that list a checked provider.
        self.network = .testnet
        let everything = try XCTUnwrap(Self.expected["\(restricted ? "restricted" : "allowed")/\(segment.rawValue)/nil"])
        let idsByName = Dictionary(uniqueKeysWithValues: Self.cardsRelayCombinations.map { ($0.0, $0.2) })
        for (name, filter, _) in Self.cardsRelayCombinations {
            let key = "\(restricted ? "restricted" : "allowed")/\(segment.rawValue)/\(name)"
            let readsAs = restricted ? Self.readsAsWhenRestricted[name] ?? name : name
            let ids = try XCTUnwrap(idsByName[readsAs], "testnet/\(key) reads as \(readsAs)")
            // Restricted: CTX + CardsRelay is every option on testnet, so every gift card merchant (ADR-0109).
            var matching = ids
            if restricted && readsAs == "ctx+cr" { matching = Self.everyGiftCardMerchant }
            if restricted && readsAs == "dash+ctx+cr" { matching = Self.everyGiftCardMerchant.union(["dash-only"]) }
            matching.subtract(Self.mo1183HiddenWithoutAnActiveEntry)
            XCTAssertEqual(try merchantIds(segment: segment, filter: filter), everything.filter { matching.contains($0) },
                           "testnet/\(key) (reads as \(readsAs))")
        }
    }

    /// Testnet and mainnet, with CardsRelay checked. Ids are the merchants that may appear; the order and the segment
    /// come
    /// from the «nil» list, and PiggyCards-restricted merchants are already absent from it.
    private static let everyGiftCardMerchant: Set<String> = [
        "ctx-only", "piggy-only", "ctx-piggy", "cr-only", "ctx-cr", "piggy-cr", "no-provider", "unknown-provider",
        "ctx-disabled",
    ]

    private static let cardsRelayCombinations: [(String, [Option]?, Set<String>)] = {
        let everyGiftCard = everyGiftCardMerchant
        let everything = everyGiftCard.union(["dash-only"])
        return [
            ("cr", [.cardsRelay], ["cr-only", "ctx-cr", "piggy-cr"]),
            ("ctx+cr", [.ctx, .cardsRelay], ["ctx-only", "ctx-piggy", "cr-only", "ctx-cr", "piggy-cr"]),
            ("piggy+cr", [.piggyCards, .cardsRelay], ["piggy-only", "ctx-piggy", "cr-only", "ctx-cr", "piggy-cr"]),
            ("ctx+piggy+cr", [.ctx, .piggyCards, .cardsRelay], everyGiftCard),
            ("dash+cr", [.dash, .cardsRelay], ["cr-only", "ctx-cr", "piggy-cr", "dash-only"]),
            ("dash+ctx+cr", [.dash, .ctx, .cardsRelay],
             ["ctx-only", "ctx-piggy", "cr-only", "ctx-cr", "piggy-cr", "dash-only"]),
            ("dash+ctx+piggy+cr", [.dash, .ctx, .piggyCards, .cardsRelay], everything),
        ]
    }()

    // MARK: Recorded results (develop's rules)

    private static let expected: [String: [String]] = [
        "allowed/onlineOnly/nil": ["cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider"],
        "allowed/onlineOnly/none": [],
        "allowed/onlineOnly/dash": [],
        "allowed/onlineOnly/ctx": ["ctx-only"],
        "allowed/onlineOnly/piggy": ["piggy-only"],
        "allowed/onlineOnly/dash+ctx": ["cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider"],
        "allowed/onlineOnly/dash+piggy": ["cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider"],
        "allowed/onlineOnly/ctx+piggy": ["cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider"],
        "allowed/onlineOnly/dash+ctx+piggy": ["cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider"],
        "allowed/onlineAndBoth/nil": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider", "piggy-only",
            "unknown-provider",
        ],
        "allowed/onlineAndBoth/none": [],
        "allowed/onlineAndBoth/dash": ["dash-only"],
        "allowed/onlineAndBoth/ctx": ["ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy"],
        "allowed/onlineAndBoth/piggy": ["ctx-piggy", "piggy-only"],
        "allowed/onlineAndBoth/dash+ctx": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider", "piggy-only",
            "unknown-provider",
        ],
        "allowed/onlineAndBoth/dash+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider", "piggy-only",
            "unknown-provider",
        ],
        "allowed/onlineAndBoth/ctx+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "no-provider", "piggy-only",
            "unknown-provider",
        ],
        "allowed/onlineAndBoth/dash+ctx+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider", "piggy-only",
            "unknown-provider",
        ],
        "allowed/nearby/nil": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "allowed/nearby/none": [],
        "allowed/nearby/dash": ["dash-only"],
        "allowed/nearby/ctx": ["ctx-cr", "ctx-disabled", "ctx-piggy"],
        "allowed/nearby/piggy": ["ctx-piggy", "piggy-cr"],
        "allowed/nearby/dash+ctx": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "allowed/nearby/dash+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "allowed/nearby/ctx+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "piggy-cr"],
        "allowed/nearby/dash+ctx+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "allowed/all/nil": [
            "cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider", "ctx-cr", "ctx-disabled",
            "ctx-piggy", "dash-only", "piggy-cr",
        ],
        "allowed/all/none": [],
        "allowed/all/dash": ["dash-only"],
        "allowed/all/ctx": ["ctx-only", "ctx-cr", "ctx-disabled", "ctx-piggy"],
        "allowed/all/piggy": ["piggy-only", "ctx-piggy", "piggy-cr"],
        "allowed/all/dash+ctx": [
            "cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider", "ctx-cr", "ctx-disabled",
            "ctx-piggy", "dash-only", "piggy-cr",
        ],
        "allowed/all/dash+piggy": [
            "cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider", "ctx-cr", "ctx-disabled",
            "ctx-piggy", "dash-only", "piggy-cr",
        ],
        "allowed/all/ctx+piggy": [
            "cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider", "ctx-cr", "ctx-disabled",
            "ctx-piggy", "piggy-cr",
        ],
        "allowed/all/dash+ctx+piggy": [
            "cr-only", "ctx-only", "no-provider", "piggy-only", "unknown-provider", "ctx-cr", "ctx-disabled",
            "ctx-piggy", "dash-only", "piggy-cr",
        ],
        "restricted/onlineOnly/nil": ["cr-only", "ctx-only", "no-provider", "unknown-provider"],
        "restricted/onlineOnly/none": [],
        "restricted/onlineOnly/dash": [],
        "restricted/onlineOnly/ctx": ["ctx-only"],
        "restricted/onlineOnly/piggy": [],
        "restricted/onlineOnly/dash+ctx": ["cr-only", "ctx-only", "no-provider", "unknown-provider"],
        "restricted/onlineOnly/dash+piggy": ["cr-only", "ctx-only", "no-provider", "unknown-provider"],
        "restricted/onlineOnly/ctx+piggy": ["cr-only", "ctx-only", "no-provider", "unknown-provider"],
        "restricted/onlineOnly/dash+ctx+piggy": ["cr-only", "ctx-only", "no-provider", "unknown-provider"],
        "restricted/onlineAndBoth/nil": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider",
            "unknown-provider",
        ],
        "restricted/onlineAndBoth/none": [],
        "restricted/onlineAndBoth/dash": ["dash-only"],
        "restricted/onlineAndBoth/ctx": ["ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy"],
        "restricted/onlineAndBoth/piggy": ["ctx-piggy"],
        "restricted/onlineAndBoth/dash+ctx": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider",
            "unknown-provider",
        ],
        "restricted/onlineAndBoth/dash+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider",
            "unknown-provider",
        ],
        "restricted/onlineAndBoth/ctx+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "no-provider", "unknown-provider",
        ],
        "restricted/onlineAndBoth/dash+ctx+piggy": [
            "cr-only", "ctx-cr", "ctx-disabled", "ctx-only", "ctx-piggy", "dash-only", "no-provider",
            "unknown-provider",
        ],
        "restricted/nearby/nil": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "restricted/nearby/none": [],
        "restricted/nearby/dash": ["dash-only"],
        "restricted/nearby/ctx": ["ctx-cr", "ctx-disabled", "ctx-piggy"],
        "restricted/nearby/piggy": ["ctx-piggy", "piggy-cr"],
        "restricted/nearby/dash+ctx": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "restricted/nearby/dash+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "restricted/nearby/ctx+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "piggy-cr"],
        "restricted/nearby/dash+ctx+piggy": ["ctx-cr", "ctx-disabled", "ctx-piggy", "dash-only", "piggy-cr"],
        "restricted/all/nil": [
            "cr-only", "ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy",
            "dash-only", "piggy-cr",
        ],
        "restricted/all/none": [],
        "restricted/all/dash": ["dash-only"],
        "restricted/all/ctx": ["ctx-only", "ctx-cr", "ctx-disabled", "ctx-piggy"],
        "restricted/all/piggy": ["ctx-piggy", "piggy-cr"],
        "restricted/all/dash+ctx": [
            "cr-only", "ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy",
            "dash-only", "piggy-cr",
        ],
        "restricted/all/dash+piggy": [
            "cr-only", "ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy",
            "dash-only", "piggy-cr",
        ],
        "restricted/all/ctx+piggy": [
            "cr-only", "ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy",
            "piggy-cr",
        ],
        "restricted/all/dash+ctx+piggy": [
            "cr-only", "ctx-only", "no-provider", "unknown-provider", "ctx-cr", "ctx-disabled", "ctx-piggy",
            "dash-only", "piggy-cr",
        ],
    ]
}
