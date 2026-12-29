//
//  MerchantFiltersViewModelCardsRelayTests.swift
//  DashWalletTests
//

import XCTest
@testable import dashpay

/// The list filter with «CardsRelay gift card» as a provider option (AC-02, AC-10, AC-11): options per
/// network, defaults, Reset, the last-option flip and `hasChanges`. The offered snapshot is injected; the checked
/// options are read from what the filter would apply (`buildFilters()`).
@MainActor
final class MerchantFiltersViewModelCardsRelayTests: XCTestCase {
    private typealias Option = PointOfUseListFilters.SpendingOptions

    private func makeViewModel(network: WalletEnvironment.NetworkKind = .testnet, restricted: Bool = false,
                               filters: PointOfUseListFilters? = nil) -> MerchantFiltersViewModel {
        MerchantFiltersViewModel(
            filters: filters,
            filterGroups: [.paymentType, .denominationType],
            offeredProviders: OfferedGiftCardProviders(network: network, piggyCardsRestricted: restricted))
    }

    private func checked(_ viewModel: MerchantFiltersViewModel) -> Set<Option> {
        Set(viewModel.buildFilters()?.merchantPaymentTypes ?? [])
    }

    private func filters(checking options: [Option],
                         denomination: PointOfUseListFilters.DenominationType = .both) -> PointOfUseListFilters {
        PointOfUseListFilters(sortBy: .name, merchantPaymentTypes: options, radius: .twenty, territory: nil,
                              denominationType: denomination)
    }

    // MARK: Options per network

    func testTestnetOffersCardsRelayNextToTheOtherProviders() {
        XCTAssertEqual(makeViewModel(network: .testnet).providerOptions, [.ctx, .piggyCards, .cardsRelay])
    }

    func testDevnetHasNoCardsRelayOption() {
        XCTAssertEqual(makeViewModel(network: .devnet).providerOptions, [.ctx, .piggyCards])
    }

    /// A restricted region narrows the options: PiggyCards has no option there, so the filter holds no state the
    /// wallet user cannot see (ADR-0109, owner 2026-12-19).
    func testRestrictedRegionHasNoPiggyCardsOption() {
        XCTAssertEqual(makeViewModel(network: .devnet, restricted: true).providerOptions, [.ctx])
        XCTAssertEqual(makeViewModel(network: .testnet, restricted: true).providerOptions, [.ctx, .cardsRelay])
        XCTAssertEqual(checked(makeViewModel(network: .testnet, restricted: true)), [.dash, .ctx, .cardsRelay])
    }

    // MARK: Defaults and Reset

    func testDefaultsCheckEveryOptionOnTestnet() {
        let viewModel = makeViewModel(network: .testnet)
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards, .cardsRelay])
        XCTAssertFalse(viewModel.canReset)
        XCTAssertFalse(viewModel.canApply)
    }

    func testDefaultsOnDevnetNeverCheckCardsRelay() {
        XCTAssertEqual(checked(makeViewModel(network: .devnet)), [.dash, .ctx, .piggyCards])
    }

    /// A filter can name no payment option or card type, as the stored ones of a screen without those groups do.
    func testFilterNamingNoOptionReadsAsEveryOptionChecked() {
        let viewModel = makeViewModel(filters: PointOfUseListFilters())
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards, .cardsRelay])
        XCTAssertTrue(viewModel.denominationFixed)
        XCTAssertTrue(viewModel.denominationFlexible)
    }

    /// A screen without those groups (ATMs) writes neither, so the applied-filters line never names them.
    func testScreenWithoutPaymentOrCardTypeGroupsWritesNeither() {
        let viewModel = MerchantFiltersViewModel(
            filters: PointOfUseListFilters(sortBy: .distance),
            filterGroups: [.sortBy],
            offeredProviders: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false))

        for _ in 0..<2 {
            XCTAssertNil(viewModel.buildFilters()?.merchantPaymentTypes)
            XCTAssertNil(viewModel.buildFilters()?.denominationType)
            viewModel.resetFilters()
        }
    }

    func testResetChecksCardsRelayAgain() {
        let viewModel = makeViewModel()
        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertFalse(checked(viewModel).contains(.cardsRelay))
        XCTAssertTrue(viewModel.canReset)

        viewModel.resetFilters()

        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards, .cardsRelay])
        XCTAssertFalse(viewModel.canReset)
    }

    func testSavedFiltersWithoutCardsRelayKeepItUnchecked() {
        let viewModel = makeViewModel(filters: filters(checking: [.dash, .ctx, .piggyCards]))
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards])
        XCTAssertFalse(viewModel.canApply)
    }

    func testDefaultFiltersListCardsRelayWhereItIsOffered() {
        let testnet = PointOfUseListFilters.defaults(
            sortBy: .name, offeredProviders: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false))
        let devnet = PointOfUseListFilters.defaults(
            sortBy: .name, offeredProviders: OfferedGiftCardProviders(network: .devnet, piggyCardsRestricted: false))
        XCTAssertEqual(Set(testnet.merchantPaymentTypes ?? []), [.dash, .ctx, .piggyCards, .cardsRelay])
        XCTAssertEqual(Set(devnet.merchantPaymentTypes ?? []), [.dash, .ctx, .piggyCards])
    }

    func testMainnetOffersAndChecksCardsRelay() {
        let viewModel = makeViewModel(network: .mainnet)
        XCTAssertEqual(viewModel.providerOptions, [.ctx, .piggyCards, .cardsRelay])
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards, .cardsRelay])
    }

    // MARK: The last-option rule (develop's flip with CardsRelay counted as a provider option)

    func testUncheckingCardsRelayWhileOthersStayCheckedJustUnchecksIt() {
        let viewModel = makeViewModel()
        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards])
    }

    func testUncheckingTheLastProviderOptionTurnsDashOnAndProvidersOff() {
        let viewModel = makeViewModel(filters: filters(checking: [.cardsRelay]))
        XCTAssertEqual(checked(viewModel), [.cardsRelay])

        viewModel.togglePaymentMethod(.cardsRelay)

        XCTAssertEqual(checked(viewModel), [.dash])
    }

    func testUncheckingTheLastProviderOptionWhenItIsCtxFlipsToo() {
        let viewModel = makeViewModel(filters: filters(checking: [.ctx]))
        viewModel.togglePaymentMethod(.ctx)
        XCTAssertEqual(checked(viewModel), [.dash])
    }

    func testCardsRelayStillCheckedKeepsCtxUncheckable() {
        let viewModel = makeViewModel(filters: filters(checking: [.ctx, .cardsRelay]))
        viewModel.togglePaymentMethod(.ctx)
        XCTAssertEqual(checked(viewModel), [.cardsRelay])
    }

    func testUncheckingTheOnlyCheckedDashTurnsEveryOfferedProviderOn() {
        let viewModel = makeViewModel(filters: filters(checking: [.dash]))
        viewModel.togglePaymentMethod(.dash)
        XCTAssertEqual(checked(viewModel), [.ctx, .piggyCards, .cardsRelay])
    }

    func testUncheckingDashOnDevnetTurnsOnlyDevnetProvidersOn() {
        let viewModel = makeViewModel(network: .devnet, filters: filters(checking: [.dash]))
        viewModel.togglePaymentMethod(.dash)
        XCTAssertEqual(checked(viewModel), [.ctx, .piggyCards])
    }

    func testUncheckingDashWhileCardsRelayStaysCheckedJustUnchecksIt() {
        let viewModel = makeViewModel(filters: filters(checking: [.dash, .cardsRelay]))
        viewModel.togglePaymentMethod(.dash)
        XCTAssertEqual(checked(viewModel), [.cardsRelay])
    }

    /// Restricted region: a saved filter that still names PiggyCards reads as if it did not; unchecking the last
    /// visible option flips to «Pay with Dash» as anywhere else.
    func testRestrictedSavedPiggyCardsIsIgnoredAndTheLastOptionFlips() {
        let devnet = makeViewModel(network: .devnet, restricted: true,
                                    filters: filters(checking: [.ctx, .piggyCards]))
        XCTAssertEqual(checked(devnet), [.ctx])
        devnet.togglePaymentMethod(.ctx)
        XCTAssertEqual(checked(devnet), [.dash])

        let testnet = makeViewModel(network: .testnet, restricted: true,
                                    filters: filters(checking: [.dash, .piggyCards]))
        XCTAssertEqual(checked(testnet), [.dash])
        testnet.togglePaymentMethod(.dash)
        XCTAssertEqual(checked(testnet), [.ctx, .cardsRelay])
    }

    /// A filter applied with PiggyCards alone, before the restriction was found, opens as «Pay with Dash» checked:
    /// never with every option unchecked (AC-02).
    func testRestrictedSavedPiggyCardsAloneOpensAsPayWithDash() {
        let viewModel = makeViewModel(network: .testnet, restricted: true, filters: filters(checking: [.piggyCards]))
        XCTAssertEqual(checked(viewModel), [.dash])
        XCTAssertTrue(viewModel.payWithDash)
    }

    /// A saved filter that keeps no offered provider opens with both gift card types, as unchecking the last one does.
    func testRestrictedSavedPiggyCardsWithOneGiftCardTypeOpensWithBothTypes() {
        for denomination: PointOfUseListFilters.DenominationType in [.fixed, .flexible] {
            let viewModel = makeViewModel(network: .devnet, restricted: true,
                                          filters: filters(checking: [.piggyCards], denomination: denomination))
            XCTAssertTrue(viewModel.denominationFixed, "\(denomination)")
            XCTAssertTrue(viewModel.denominationFlexible, "\(denomination)")
            viewModel.togglePaymentMethod(.ctx)
            XCTAssertTrue(viewModel.denominationFixed && viewModel.denominationFlexible, "\(denomination)")
        }
    }

    /// A saved filter that still checks an offered provider keeps its gift card type.
    func testSavedProviderWithOneGiftCardTypeKeepsIt() {
        let viewModel = makeViewModel(network: .devnet, restricted: true,
                                      filters: filters(checking: [.ctx, .piggyCards], denomination: .fixed))
        XCTAssertEqual(checked(viewModel), [.ctx])
        XCTAssertTrue(viewModel.denominationFixed)
        XCTAssertFalse(viewModel.denominationFlexible)
    }

    /// The offered reading of a filter: providers not offered are dropped, nothing left reads as «Pay with Dash».
    func testOfferedPaymentTypes() {
        let restricted = OfferedGiftCardProviders(network: .devnet, piggyCardsRestricted: true)
        XCTAssertEqual(restricted.offeredPaymentTypes([.piggyCards]), [.dash])
        XCTAssertEqual(restricted.offeredPaymentTypes([.ctx, .piggyCards]), [.ctx])
        XCTAssertEqual(restricted.offeredPaymentTypes([.dash, .piggyCards, .cardsRelay]), [.dash])
        XCTAssertEqual(restricted.offeredPaymentTypes([]), [])
        let allowed = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false)
        XCTAssertEqual(allowed.offeredPaymentTypes([.piggyCards, .cardsRelay]), [.piggyCards, .cardsRelay])
    }

    /// Restricted region: the visible default is the default; a round trip through the flip lands on it again.
    func testRestrictedRoundTripThroughTheFlipReturnsToTheDefault() {
        let viewModel = makeViewModel(network: .devnet, restricted: true)
        viewModel.togglePaymentMethod(.dash)   // Dash off, CTX on
        viewModel.togglePaymentMethod(.ctx)    // the last option: flips to Dash on, CTX off
        viewModel.togglePaymentMethod(.ctx)    // CTX on again: the default as the wallet user sees it
        XCTAssertEqual(checked(viewModel), [.dash, .ctx])
        XCTAssertFalse(viewModel.canReset)
    }

    func testNoProviderLeftResetsGiftCardTypesToBoth() {
        let viewModel = makeViewModel(filters: filters(checking: [.cardsRelay]))
        viewModel.denominationFixed = false
        viewModel.denominationFlexible = true

        viewModel.togglePaymentMethod(.cardsRelay)

        XCTAssertTrue(viewModel.denominationFixed)
        XCTAssertTrue(viewModel.denominationFlexible)
    }

    func testGiftCardTypesStayWhileCardsRelayIsChecked() {
        let viewModel = makeViewModel(filters: filters(checking: [.dash, .cardsRelay]))
        viewModel.denominationFixed = false
        viewModel.denominationFlexible = true

        viewModel.togglePaymentMethod(.dash)

        XCTAssertFalse(viewModel.denominationFixed)
        XCTAssertTrue(viewModel.denominationFlexible)
    }

    // MARK: hasChanges

    func testTogglingCardsRelayEnablesApplyAndTogglingBackDisablesIt() {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.canApply)

        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertTrue(viewModel.canApply)

        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertFalse(viewModel.canApply)
    }

    func testCheckingCardsRelayOnSavedFiltersEnablesApply() {
        let viewModel = makeViewModel(filters: filters(checking: [.dash, .ctx, .piggyCards]))
        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertTrue(viewModel.canApply)
        XCTAssertEqual(checked(viewModel), [.dash, .ctx, .piggyCards, .cardsRelay])
    }

    // MARK: What the filter applies

    func testBuiltFiltersCarryTheCheckedCardsRelay() {
        let viewModel = makeViewModel(filters: filters(checking: [.cardsRelay]))
        XCTAssertEqual(viewModel.buildFilters()?.merchantPaymentTypes, [.cardsRelay])
    }
}
