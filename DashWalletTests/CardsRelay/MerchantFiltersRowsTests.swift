//
//  MerchantFiltersRowsTests.swift
//  DashWalletTests
//

import XCTest
@testable import dashpay

/// What the list filter's view draws, decided by the view model (AC-02, AC-10): the rows of «Spending
/// options» after «Dash» and whether «Gift card types» is offered.
@MainActor
final class MerchantFiltersRowsTests: XCTestCase {
    private typealias Option = PointOfUseListFilters.SpendingOptions

    private func makeViewModel(network: WalletEnvironment.NetworkKind = .testnet, restricted: Bool = false,
                               checking: [Option]? = nil,
                               filterGroups: [PointOfUseListFiltersGroup] = [.paymentType, .denominationType])
        -> MerchantFiltersViewModel {
        let filters = checking.map {
            PointOfUseListFilters(sortBy: .name, merchantPaymentTypes: $0, radius: .twenty, territory: nil,
                                  denominationType: .both)
        }
        return MerchantFiltersViewModel(
            filters: filters, filterGroups: filterGroups,
            offeredProviders: OfferedGiftCardProviders(network: network, piggyCardsRestricted: restricted))
    }

    // MARK: Rows

    func testTestnetRowsAreCtxPiggyCardsThenCardsRelayAllChecked() {
        let rows = makeViewModel().providerRows
        XCTAssertEqual(rows.map(\.option), [.ctx, .piggyCards, .cardsRelay])
        XCTAssertEqual(rows.map(\.title), ["CTX", "Piggy Cards", "CardsRelay"])
        // Every provider row says what it sells under its name (MO-1183 design).
        let giftCard = String(localized: "Gift card", comment: "Explore › Where to Spend › Filters › Spending options: subtitle under a gift card provider name, saying the provider sells gift cards.")
        XCTAssertEqual(rows.map(\.subtitle), [giftCard, giftCard, giftCard])
        // The filter row's 30x30 icon slot gets the provider's card icon from the design.
        XCTAssertEqual(rows.map(\.iconName), ["filters.card.ctx", "filters.card.piggycards", "filters.card.cardsrelay"])
        // Each icon name is an imageset of the app: a missing one leaves an empty icon slot.
        let bundle = Bundle(for: MerchantFiltersViewModel.self)
        for name in rows.map(\.iconName) {
            XCTAssertNotNil(UIImage(named: name, in: bundle, compatibleWith: nil), name)
        }
        XCTAssertEqual(rows.map(\.isChecked), [true, true, true])
    }

    func testMainnetHasNoCardsRelayRow() {
        let rows = makeViewModel(network: .mainnet).providerRows
        XCTAssertEqual(rows.map(\.option), [.ctx, .piggyCards])
    }

    func testRestrictedPiggyCardsRowIsHiddenButCardsRelayStays() {
        let rows = makeViewModel(restricted: true).providerRows
        XCTAssertEqual(rows.map(\.option), [.ctx, .cardsRelay])
    }

    func testRestrictedPiggyCardsOnMainnetLeavesOnlyCtx() {
        XCTAssertEqual(makeViewModel(network: .mainnet, restricted: true).providerRows.map(\.option), [.ctx])
    }

    /// The filter the view applies holds exactly the rows the wallet user sees (ADR-0109, owner 2026-12-19).
    func testRestrictedFilterHoldsOnlyTheVisibleOptions() {
        let viewModel = makeViewModel(restricted: true)
        XCTAssertEqual(viewModel.checkedProviders, [.ctx, .cardsRelay])
        XCTAssertEqual(viewModel.providerRows.map(\.isChecked), [true, true])
    }

    func testRowsFollowTheCheckedState() {
        let viewModel = makeViewModel(checking: [.dash, .cardsRelay])
        XCTAssertEqual(viewModel.providerRows.map(\.isChecked), [false, false, true])

        viewModel.togglePaymentMethod(.ctx)
        XCTAssertEqual(viewModel.providerRows.map(\.isChecked), [true, false, true])
    }

    func testRowsAreEmptyWithoutThePaymentTypeGroup() {
        XCTAssertTrue(makeViewModel(filterGroups: [.denominationType]).providerRows.isEmpty)
    }

    // MARK: Gift card types

    func testGiftCardTypesAreOfferedByDefault() {
        XCTAssertTrue(makeViewModel().showsGiftCardTypes)
    }

    func testGiftCardTypesAreOfferedForCardsRelayAlone() {
        XCTAssertTrue(makeViewModel(checking: [.cardsRelay]).showsGiftCardTypes)
    }

    func testGiftCardTypesAreOfferedForCtxAlone() {
        XCTAssertTrue(makeViewModel(checking: [.ctx]).showsGiftCardTypes)
    }

    func testGiftCardTypesAreOfferedForPiggyCardsAlone() {
        XCTAssertTrue(makeViewModel(checking: [.piggyCards]).showsGiftCardTypes)
    }

    func testGiftCardTypesAreHiddenWhenOnlyDashIsChecked() {
        XCTAssertFalse(makeViewModel(checking: [.dash]).showsGiftCardTypes)
    }

    func testGiftCardTypesFollowTheLastCardsRelayBeingUnchecked() {
        let viewModel = makeViewModel(checking: [.cardsRelay])
        viewModel.togglePaymentMethod(.cardsRelay)
        XCTAssertFalse(viewModel.showsGiftCardTypes)
    }

    func testGiftCardTypesAreHiddenWithoutTheDenominationGroup() {
        XCTAssertFalse(makeViewModel(filterGroups: [.paymentType]).showsGiftCardTypes)
    }
}
