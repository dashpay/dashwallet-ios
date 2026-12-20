//
//  POIDetailsProviderRowStateTests.swift
//  DashWalletTests
//
//  T10: what each «Select gift card provider» row and the single-provider block show (AC-03, AC-04, AC-06, AC-07),
//  as state of `POIDetailsViewModel`, so the SwiftUI view stays thin:
//
//      struct GiftCardProviderRowState: Equatable {
//          let provider: GiftCardProvider
//          let title: String
//          let statusText: String                 // «Fixed amounts» / «Flexible amounts» / «Temporarily unavailable»
//          let figure: GiftCardSavingsFigure?     // nil when nothing is shown (zero, or a disabled entry)
//          let isSelected: Bool
//          let isEnabled: Bool                    // false => `.disabled(true)`, read as dimmed by VoiceOver
//          let accessibilityLabel: String         // the title
//          let accessibilityValue: String         // the status text, then the figure when one is shown
//      }
//      POIDetailsViewModel.providerRowState(for:) -> GiftCardProviderRowState?   // nil: not a row of this merchant
//      POIDetailsViewModel.singleProviderState: GiftCardProviderRowState?        // nil unless exactly one provider shown
//

import Combine
@testable import dashpay
import XCTest

@MainActor
final class POIDetailsProviderRowStateTests: XCTestCase {
    private final class StubCTX: DashSpendRepository {
        var isUserSignedIn = false
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(false).eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { Just(nil).eraseToAnyPublisher() }
        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}
    }

    private final class StubCardsRelay: CardsRelaySessionControl {
        @Published var isUserSignedIn = false
        @Published var email: String?
        @Published var isRemovalPending = false
        var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { $isRemovalPending.eraseToAnyPublisher() }
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { $isUserSignedIn.eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { $email.eraseToAnyPublisher() }
        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}
        func checkSession() async throws {}
        func signOutTarget() -> CardsRelayCallContext { CardsRelayCallContext(walletId: nil, network: .testnet) }
        func signOut(from target: CardsRelayCallContext) async throws {}
    }

    private struct Entry {
        var id: String
        var percent = 0
        var type = "min-max"
        var isEnabled: Bool? = true
    }

    private static let networkKey = "CURRENT_CHAIN_TYPE_KEY"
    private var savedNetwork: Any?
    private let ctx = StubCTX()
    private let cardsRelay = StubCardsRelay()
    private let unavailable = String(localized: "Temporarily unavailable", comment: "DashSpend")
    private let fixed = String(localized: "Fixed amounts", comment: "DashSpend")
    private let flexible = String(localized: "Flexible amounts", comment: "DashSpend")

    override func setUp() {
        super.setUp()
        savedNetwork = UserDefaults.standard.object(forKey: Self.networkKey)
        UserDefaults.standard.set(WalletEnvironment.NetworkKind.testnet.rawValue, forKey: Self.networkKey)
    }

    override func tearDown() {
        if let savedNetwork {
            UserDefaults.standard.set(savedNetwork, forKey: Self.networkKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.networkKey)
        }
        super.tearDown()
    }

    private func mainQueueTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func makeViewModel(_ entries: [Entry],
                               ctxMerchantEnabled: ((String) async throws -> Bool)? = nil) async -> POIDetailsViewModel {
        let merchantData = ExplorePointOfUse.Merchant(
            merchantId: "merchant-t10", paymentMethod: .giftCard, type: .online, deeplink: "https://example.com/gift",
            savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
            giftCardProviders: entries.map {
                .init(providerId: $0.id, savingsPercentage: $0.percent, denominationsType: $0.type, sourceId: nil,
                      isEnabled: $0.isEnabled)
            })
        let point = ExplorePointOfUse(
            id: 0, name: "Test Merchant", category: .merchant(merchantData),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
        let dependencies = POIDetailsViewModel.Dependencies(
            ctx: ctx, cardsRelay: cardsRelay,
            canOpenURL: { _ in true }, ctxMerchantEnabled: ctxMerchantEnabled,
            offered: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false))
        let viewModel = POIDetailsViewModel(merchant: point, dependencies: dependencies)
        await mainQueueTurn()
        return viewModel
    }

    // MARK: - AC-03 / AC-04: the figure

    func testDiscountRowShowsNameCardTypeAndASavingFigure() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 1000, type: "fixed")])
        let row = vm.providerRowState(for: .cardsRelay)
        XCTAssertEqual(row?.title, GiftCardProvider.cardsRelay.displayName)
        XCTAssertEqual(row?.statusText, fixed)
        XCTAssertEqual(row?.figure, GiftCardSavingsFigure(basisPoints: 1000))
        XCTAssertEqual(row?.figure?.text, "-10%")
        XCTAssertEqual(row?.isEnabled, true)
        XCTAssertEqual(row?.isSelected, false, "CTX is the first choosable row, not CardsRelay")
        let ctxRow = vm.providerRowState(for: .ctx)
        XCTAssertEqual(ctxRow?.statusText, flexible)
        XCTAssertEqual(ctxRow?.isSelected, true)
        XCTAssertEqual(ctxRow?.figure?.text, "-5%")
    }

    func testPremiumRowShowsPlusNeverMinus() async {
        let vm = await makeViewModel([Entry(id: "ctx"), Entry(id: "cardsrelay", percent: -920)])
        let row = vm.providerRowState(for: .cardsRelay)
        XCTAssertEqual(row?.figure?.text, "+9.2%")
        XCTAssertEqual(row?.accessibilityValue.contains("-9.2%"), false)
        XCTAssertEqual(row?.accessibilityValue.contains("+9.2%"), true)
    }

    func testZeroSavingsRowShowsNoFigure() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 0)])
        XCTAssertNotNil(vm.providerRowState(for: .cardsRelay), "the row exists")
        XCTAssertNil(vm.providerRowState(for: .cardsRelay)?.figure)
    }

    func testRowAccessibilityReadsTitleThenCardTypeAndFigure() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 1000, type: "fixed")])
        let row = vm.providerRowState(for: .cardsRelay)
        XCTAssertEqual(row?.accessibilityLabel, GiftCardProvider.cardsRelay.displayName)
        XCTAssertEqual(row?.accessibilityValue.hasPrefix(fixed), true)
        XCTAssertEqual(row?.accessibilityValue.contains("-10%"), true)
    }

    func testMerchantWithoutCardsRelayHasNoCardsRelayRow() async {
        let vm = await makeViewModel([Entry(id: "ctx")])
        XCTAssertNil(vm.providerRowState(for: .cardsRelay))
    }

    // MARK: - AC-06: a disabled entry in the picker

    func testDisabledCardsRelayRowIsGreyedUnavailableWithoutFigureAndNotChosen() async {
        for mark in [false, nil] as [Bool?] {
            let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 1000, isEnabled: mark)])
            XCTAssertEqual(vm.sortedProviders, [.ctx, .cardsRelay], "mark \(String(describing: mark))")
            let row = vm.providerRowState(for: .cardsRelay)
            XCTAssertEqual(row?.statusText, unavailable, "mark \(String(describing: mark))")
            XCTAssertNil(row?.figure, "a figure was shown on a disabled entry")
            XCTAssertEqual(row?.isEnabled, false)
            XCTAssertEqual(row?.isSelected, false)
            XCTAssertEqual(row?.accessibilityLabel, GiftCardProvider.cardsRelay.displayName)
            XCTAssertEqual(row?.accessibilityValue, unavailable, "VoiceOver reads title + unavailable (+ system «dimmed»)")
        }
    }

    func testActivatingTheDisabledRowChangesNothing() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 1000, isEnabled: false)])
        XCTAssertEqual(vm.selectedProvider, .ctx)
        vm.selectProvider(.cardsRelay)
        XCTAssertEqual(vm.selectedProvider, .ctx)
        XCTAssertEqual(vm.providerRowState(for: .cardsRelay)?.isSelected, false)
        XCTAssertEqual(vm.providerRowState(for: .ctx)?.isSelected, true)
    }

    func testEveryRowIsEnabledExactlyWhenTheViewModelLetsItBeChosen() async {
        let vm = await makeViewModel([Entry(id: "ctx"), Entry(id: "cardsrelay", percent: 100, isEnabled: false)])
        for provider in vm.sortedProviders {
            XCTAssertEqual(vm.providerRowState(for: provider)?.isEnabled, vm.isChoosable(provider), "\(provider)")
        }
    }

    /// One rule for every provider (owner, 2026-12-19): a CTX or PiggyCards whose every entry is disabled is greyed,
    /// «Temporarily unavailable», shows no figure and cannot be chosen, like a disabled CardsRelay entry.
    func testDisabledCTXAndPiggyCardsRowsAreGreyedUnavailableAndNotChosen() async {
        for id in ["ctx", "piggycards"] {
            let provider: GiftCardProvider = id == "ctx" ? .ctx : .piggyCards
            let vm = await makeViewModel([Entry(id: id, percent: 900, isEnabled: false),
                                          Entry(id: "cardsrelay", percent: 100)])
            let row = vm.providerRowState(for: provider)
            XCTAssertEqual(row?.statusText, unavailable, id)
            XCTAssertNil(row?.figure, "\(id): a figure was shown on a disabled entry")
            XCTAssertEqual(row?.isEnabled, false, id)
            XCTAssertFalse(vm.isChoosable(provider), id)
            XCTAssertEqual(vm.selectedProvider, .cardsRelay, "\(id): the default skipped the disabled row")
            vm.selectProvider(provider)
            XCTAssertEqual(vm.selectedProvider, .cardsRelay, "\(id): a tap on the disabled row changed the choice")
        }
    }

    /// A merchant whose only provider is a disabled CTX entry: nothing chosen, «Buy» opens nothing (as AC-07).
    func testSingleDisabledCTXBlockHasNothingChosenAndBuyUnavailable() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500, isEnabled: false)])
        XCTAssertEqual(vm.singleProviderState?.statusText, unavailable)
        XCTAssertEqual(vm.singleProviderState?.isEnabled, false)
        XCTAssertNil(vm.selectedProvider)
        XCTAssertEqual(vm.buyAction, .none)
    }

    /// An enabled CTX entry beside a disabled one keeps CTX choosable, with the enabled entry's figure (G2).
    func testCTXWithAnEnabledAndADisabledEntryStaysChoosable() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 900, isEnabled: false), Entry(id: "ctx", percent: 300)])
        XCTAssertTrue(vm.isChoosable(.ctx))
        XCTAssertEqual(vm.singleProviderState?.figure?.text, "-3%")
        XCTAssertEqual(vm.selectedProvider, .ctx)
    }

    // MARK: - AC-11: CTX rows are unchanged

    func testCTXRowUnavailableByTheLiveCallStaysEnabledAndChoosable() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500), Entry(id: "cardsrelay", percent: 1000)],
                                     ctxMerchantEnabled: { _ in false })
        let deadline = Date().addingTimeInterval(2)
        while vm.merchantEnabled, Date() < deadline { await mainQueueTurn() }
        XCTAssertFalse(vm.merchantEnabled)
        let row = vm.providerRowState(for: .ctx)
        XCTAssertEqual(row?.statusText, unavailable)
        XCTAssertEqual(row?.isEnabled, true, "CTX's own check must not grey the row")
        XCTAssertEqual(row?.figure?.text, "-5%", "the CTX figure is unchanged")
        XCTAssertTrue(vm.isChoosable(.ctx))
        XCTAssertEqual(vm.providerRowState(for: .cardsRelay)?.statusText, flexible, "the live CTX call does not touch CardsRelay")
    }

    /// A premium is provider-neutral: a CTX or PiggyCards entry priced above face value shows «+x%» too, where develop
    /// showed no figure (the difference AC-11 names).
    func testCTXAndPiggyCardsPremiumRowsShowPlusNeverMinus() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: -500), Entry(id: "piggycards", percent: -350)])
        let ctxRow = vm.providerRowState(for: .ctx)
        XCTAssertEqual(ctxRow?.figure?.text, "+5%")
        XCTAssertEqual(ctxRow?.accessibilityValue.contains("+5%"), true)
        let piggyRow = vm.providerRowState(for: .piggyCards)
        XCTAssertEqual(piggyRow?.figure?.text, "+3.5%")
        XCTAssertEqual(piggyRow?.accessibilityValue.contains("-3.5%"), false)

        let single = await makeViewModel([Entry(id: "ctx", percent: -500)])
        XCTAssertEqual(single.singleProviderState?.figure?.text, "+5%")
    }

    // MARK: - AC-03 / AC-04 / AC-07: the single-provider block

    /// The explore data may list one provider twice (two CTX rows, or PiggyCards under both of its explore ids). The
    /// details show each provider once, from its first entry in rank order, so a merchant whose entries are all one
    /// provider gets that provider's single-provider block, not a blank one.
    func testTwoCTXEntriesShowOneCTXSingleProviderBlock() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 300), Entry(id: "ctx", percent: 500, type: "fixed")])
        XCTAssertEqual(vm.sortedProviders, [.ctx])
        XCTAssertFalse(vm.showProviderPicker)
        XCTAssertEqual(vm.selectedProvider, .ctx)
        let block = vm.singleProviderState
        XCTAssertEqual(block?.title, GiftCardProvider.ctx.displayName)
        XCTAssertEqual(block?.figure?.text, "-5%")
        XCTAssertEqual(block?.statusText, fixed)
    }

    func testPiggyCardsUnderBothExploreIdsIsOneRowBesideCTX() async {
        let vm = await makeViewModel([Entry(id: "piggycards", percent: 800), Entry(id: "ctx", percent: 500),
                                      Entry(id: "piggy cards", percent: 200)])
        XCTAssertEqual(vm.sortedProviders, [.piggyCards, .ctx])
        XCTAssertTrue(vm.showProviderPicker)
        XCTAssertEqual(vm.providerRowState(for: .piggyCards)?.figure?.text, "-8%")
        XCTAssertNil(vm.singleProviderState)
    }

    /// Two entries of one provider with equal savings: the earlier explore row wins (AC-11), whatever its card type.
    func testEqualSavingsOfOneProviderShowTheEarlierExploreRow() async {
        let rangeFirst = await makeViewModel([Entry(id: "ctx", percent: 500),
                                              Entry(id: "ctx", percent: 500, type: "fixed")])
        XCTAssertEqual(rangeFirst.singleProviderState?.statusText, flexible)

        let fixedFirst = await makeViewModel([Entry(id: "ctx", percent: 500, type: "fixed"),
                                              Entry(id: "ctx", percent: 500)])
        XCTAssertEqual(fixedFirst.singleProviderState?.statusText, fixed)

        let piggy = await makeViewModel([Entry(id: "piggy cards", percent: 400, type: "fixed"),
                                         Entry(id: "ctx", percent: 300), Entry(id: "piggycards", percent: 400)])
        XCTAssertEqual(piggy.providerRowState(for: .piggyCards)?.statusText, fixed)
    }

    func testSingleCardsRelayBlockShowsNameCardTypeAndSavingAndIsChosen() async {
        let vm = await makeViewModel([Entry(id: "cardsrelay", percent: 1000, type: "fixed")])
        let block = vm.singleProviderState
        XCTAssertEqual(block?.title, GiftCardProvider.cardsRelay.displayName)
        XCTAssertEqual(block?.statusText, fixed)
        XCTAssertEqual(block?.figure?.text, "-10%")
        XCTAssertEqual(block?.isEnabled, true)
        XCTAssertEqual(vm.selectedProvider, .cardsRelay)
    }

    func testSingleCardsRelayPremiumBlockShowsPlus() async {
        let vm = await makeViewModel([Entry(id: "cardsrelay", percent: -920)])
        XCTAssertEqual(vm.singleProviderState?.figure?.text, "+9.2%")
    }

    func testSingleCardsRelayZeroSavingsBlockShowsNoFigure() async {
        let vm = await makeViewModel([Entry(id: "cardsrelay", percent: 0)])
        XCTAssertNotNil(vm.singleProviderState)
        XCTAssertNil(vm.singleProviderState?.figure)
    }

    func testSingleDisabledCardsRelayBlockIsUnavailableNothingChosenAndBuyUnavailable() async {
        for signedIn in [false, true] {
            cardsRelay.isUserSignedIn = signedIn
            cardsRelay.email = signedIn ? "user@example.com" : nil
            let vm = await makeViewModel([Entry(id: "cardsrelay", percent: 1000, isEnabled: false)])
            let block = vm.singleProviderState
            XCTAssertEqual(block?.title, GiftCardProvider.cardsRelay.displayName, "signedIn \(signedIn)")
            XCTAssertEqual(block?.statusText, unavailable)
            XCTAssertNil(block?.figure)
            XCTAssertEqual(block?.isEnabled, false)
            XCTAssertEqual(block?.isSelected, false)
            XCTAssertEqual(block?.accessibilityValue, unavailable)
            XCTAssertNil(vm.selectedProvider)
            XCTAssertEqual(vm.buyAction, .none, "Buy opened something, not even the merchant's link")
            XCTAssertFalse(vm.showsLoginRow)
        }
    }

    func testNoSingleProviderStateWhenThePickerIsShown() async {
        let vm = await makeViewModel([Entry(id: "ctx"), Entry(id: "cardsrelay", percent: 100)])
        XCTAssertNil(vm.singleProviderState)
    }

    func testSingleCTXBlockIsUnchanged() async {
        let vm = await makeViewModel([Entry(id: "ctx", percent: 500)])
        XCTAssertEqual(vm.singleProviderState?.title, GiftCardProvider.ctx.displayName)
        XCTAssertEqual(vm.singleProviderState?.statusText, flexible)
        XCTAssertEqual(vm.singleProviderState?.figure?.text, "-5%")
        XCTAssertEqual(vm.singleProviderState?.isEnabled, true)
    }
}
