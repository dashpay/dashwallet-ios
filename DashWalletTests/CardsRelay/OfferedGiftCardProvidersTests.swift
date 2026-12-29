//
//  OfferedGiftCardProvidersTests.swift
//  DashWalletTests
//
//  The providers offered to a wallet user depend on the network and on whether PiggyCards is
//  restricted in the user's region (AC-10): CardsRelay exists on testnet and mainnet, CTX always, and
//  PiggyCards unless its region is restricted. These tests pin the offered set over that matrix
//  and that every explore provider text maps through `GiftCardProvider`'s one mapping.
//
//  PiggyCards is not wrapped in `PIGGYCARDS_ENABLED`: the test target does not define it, and
//  the `dashpay` host app these tests import is built with it in every configuration.
//

import XCTest
@testable import dashpay

final class OfferedGiftCardProvidersTests: XCTestCase {

    // MARK: - Offered set

    func testMainnetUnrestrictedOffersAllProviders() {
        let offered = OfferedGiftCardProviders(network: .mainnet, piggyCardsRestricted: false)
        XCTAssertEqual(offered.providers, [.ctx, .piggyCards, .cardsRelay])
    }

    func testMainnetRestrictedOffersCTXAndCardsRelay() {
        let offered = OfferedGiftCardProviders(network: .mainnet, piggyCardsRestricted: true)
        XCTAssertEqual(offered.providers, [.ctx, .cardsRelay])
    }

    func testTestnetUnrestrictedOffersAllProviders() {
        let offered = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false)
        XCTAssertEqual(offered.providers, [.ctx, .piggyCards, .cardsRelay])
    }

    func testTestnetRestrictedOffersCTXAndCardsRelay() {
        let offered = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: true)
        XCTAssertEqual(offered.providers, [.ctx, .cardsRelay])
    }

    func testCardsRelayIsNeverOfferedOnDevnetOrTheLocalNetwork() {
        for network in [WalletEnvironment.NetworkKind.devnet, .local] {
            for restricted in [false, true] {
                let offered = OfferedGiftCardProviders(network: network, piggyCardsRestricted: restricted)
                XCTAssertFalse(offered.contains(.cardsRelay), "\(network), restricted \(restricted)")
                XCTAssertTrue(offered.contains(.ctx), "\(network), restricted \(restricted)")
            }
        }
    }

    /// The offered set and the server table are two switches: a network must be in both or in neither.
    func testCardsRelayIsOfferedExactlyWhereItHasAServer() {
        for network in WalletEnvironment.NetworkKind.allCases {
            let offered = OfferedGiftCardProviders(network: network, piggyCardsRestricted: false)
            XCTAssertEqual(offered.contains(.cardsRelay), CardsRelayConstants.baseURL(for: network) != nil,
                           "network \(network)")
        }
    }

    func testRestrictedRegionNeverOffersPiggyCards() {
        for network in WalletEnvironment.NetworkKind.allCases {
            let offered = OfferedGiftCardProviders(network: network, piggyCardsRestricted: true)
            XCTAssertFalse(offered.contains(.piggyCards), "network \(network)")
        }
    }

    func testExploreIdsSplitIntoOfferedAndNotOffered() {
        let offered = OfferedGiftCardProviders(network: .devnet, piggyCardsRestricted: true)
        XCTAssertEqual(offered.offeredExploreIds, Set(GiftCardProvider.ctx.exploreIds))
        XCTAssertEqual(
            offered.notOfferedExploreIds,
            Set(GiftCardProvider.piggyCards.exploreIds + GiftCardProvider.cardsRelay.exploreIds))
    }

    // MARK: - One mapping of explore provider text

    func testEveryExploreAliasMapsToItsProvider() {
        for provider in GiftCardProvider.allCases {
            let expected: [String]
            switch provider {
            case .ctx: expected = ["ctx"]
            case .piggyCards: expected = ["piggycards", "piggy cards"]
            case .cardsRelay: expected = ["cardsrelay"]
            }
            XCTAssertEqual(Set(provider.exploreIds), Set(expected), "\(provider)")
            for alias in expected {
                XCTAssertEqual(GiftCardProvider.from(exploreId: alias), provider, alias)
            }
        }
    }

    func testMappingIgnoresCase() {
        XCTAssertEqual(GiftCardProvider.from(exploreId: "CTX"), .ctx)
        XCTAssertEqual(GiftCardProvider.from(exploreId: "Piggy Cards"), .piggyCards)
        XCTAssertEqual(GiftCardProvider.from(exploreId: "CardsRelay"), .cardsRelay)
    }

    func testUnknownProviderTextMapsToNil() {
        XCTAssertNil(GiftCardProvider.from(exploreId: "unknown"))
        XCTAssertNil(GiftCardProvider.from(exploreId: ""))
    }
}
