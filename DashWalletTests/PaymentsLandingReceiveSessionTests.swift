//
//  PaymentsLandingReceiveSessionTests.swift
//  DashWalletTests
//

import Combine
@testable import dashpay
import SwiftDashSDK
import SwiftData
import XCTest

/// A source that answers each request, in the same call, with the next
/// result the test scripted, as the app's SDK-backed source does.
@MainActor
final class ScriptedShieldedAddressSource: ShieldedReceiveAddressSource {
    private var answers: [ShieldedReceiveAddress]
    private(set) var callCount = 0

    init(_ answers: ShieldedReceiveAddress...) {
        self.answers = answers
    }

    func receiveAddress(walletId: Data) -> ShieldedReceiveAddress {
        callCount += 1
        guard !answers.isEmpty else {
            XCTFail("request \(callCount) has no scripted answer")
            return .unavailable
        }
        return answers.removeFirst()
    }
}

/// The wallet the receipt watchers read, faked: a running testnet wallet
/// whose persisted and projected shielded rows the test sets.
final class FakeReceiptSources: @unchecked Sendable {
    private let lock = NSLock()
    private var persisted: Set<String> = []
    private var projected: [ShieldedActivityItem] = []
    private(set) var baselineReads = 0
    let syncResults = PassthroughSubject<Void, Never>()

    /// A shielded payment lands: persisted and projected from now on.
    func receive(_ item: ShieldedActivityItem) {
        lock.withLock {
            persisted.insert(item.id)
            projected.append(item)
        }
    }

    func sources(walletId: Data) -> ReceiptWatchingSources {
        ReceiptWatchingSources(
            walletContext: { ReceiptWalletContext(walletId: walletId, environment: .testnet, isRunning: true) },
            persistedShieldedActivityIds: { [self] in
                lock.withLock {
                    baselineReads += 1
                    return persisted
                }
            },
            projectedShieldedActivity: { [self] in lock.withLock { projected } },
            shieldedSyncResults: { [syncResults] _ in syncResults.eraseToAnyPublisher() },
            requestShieldedRefresh: {})
    }

    static func receivedItem(_ id: UInt8) -> ShieldedActivityItem {
        ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: Data(repeating: 9, count: 32), accountIndex: 0, entryId: Data(repeating: id, count: 32),
            kindTag: ShieldedActivityItem.Kind.received.rawValue, direction: 0, status: 1, amount: 5_000_000,
            fee: 0, hasFee: false, blockHeight: 1, hasBlockHeight: true, createdAtMs: 1_800_000_000_000,
            identityId: Data(), counterparty: Data(), memo: Data(), noteCmxs: Data(), spentNullifiers: Data()))
    }
}

@MainActor
final class PaymentsLandingReceiveSessionTests: XCTestCase {
    private static let walletId = Data(repeating: 9, count: 32)

    private func makeViewModel(
        activeTab: PaymentsLandingTab = .receive,
        network: ReceiveOption = .shielded,
        source: ScriptedShieldedAddressSource,
        walletId: Data? = PaymentsLandingReceiveSessionTests.walletId,
        receiptSources: ReceiptWatchingSources = .live,
        shieldedRunning: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher(),
        shieldedBound: AnyPublisher<Bool, Never> = Empty().eraseToAnyPublisher()
    ) -> PaymentsLandingViewModel {
        PaymentsLandingViewModel(
            activeTab: activeTab,
            network: network,
            shieldedAddressSource: source,
            activeWalletId: { walletId },
            receiptSources: receiptSources,
            shieldedRunning: shieldedRunning,
            shieldedBound: shieldedBound)
    }

    private struct WaitTimedOut: Error {}

    /// Spins the main run loop until `condition` holds or 2 s pass. A timeout
    /// fails and throws, so the test stops before it completes a request
    /// that was never made.
    private func waitUntil(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out: \(message)", file: file, line: line)
                throw WaitTimedOut()
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    /// Lets queued main-actor work run, for asserting that nothing changes.
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    func testSessionShowsTheFreshAddressInTheSameCall() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)

        viewModel.beginReceiveSession()

        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.fresh("tdash1fresh-a")))
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
        XCTAssertFalse(viewModel.isShowingShieldedFallback)
    }

    func testEachSessionShowsItsOwnAddress() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"), .fresh("tdash1fresh-b"))
        let viewModel = makeViewModel(source: source)

        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-b", "a new session never shows the previous address")
    }

    func testAppAndSettingsTicksNeverReplaceTheAddress() async {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()

        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.post(name: .advancedModeDidChange, object: nil)
        viewModel.setReceiveSurfaceVisible(true)
        viewModel.setReceiptWatchingObscured(false)
        await settle()

        XCTAssertEqual(source.callCount, 1, "no derivation outside a session start")
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
    }

    func testFallbackIsOnlyEverShownWithTheWarning() {
        let source = ScriptedShieldedAddressSource(.fallback("tdash1default"), .fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.currentAddress, "tdash1default")
        XCTAssertTrue(viewModel.isShowingShieldedFallback, "the default address is never shown without the warning")

        // The next session tries for a fresh address again and drops the warning.
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
        XCTAssertFalse(viewModel.isShowingShieldedFallback)
    }

    func testUnavailableShowsNoAddress() {
        let source = ScriptedShieldedAddressSource(.unavailable)
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.unavailable))
        XCTAssertNil(viewModel.currentAddress)
        XCTAssertFalse(viewModel.isShowingShieldedFallback)
    }

    func testNoWalletMeansUnavailableWithoutAskingTheSource() {
        let source = ScriptedShieldedAddressSource()
        let viewModel = makeViewModel(source: source, walletId: nil)
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.unavailable))
        XCTAssertEqual(source.callCount, 0)
    }

    func testCoreSelectedDerivesNoShieldedAddress() {
        let source = ScriptedShieldedAddressSource()
        let viewModel = makeViewModel(network: .core, source: source)
        viewModel.beginReceiveSession()
        XCTAssertEqual(source.callCount, 0)
    }

    /// The switch itself carries the fresh address, so the card slides in
    /// with its QR.
    func testSwitchingToShieldedShowsTheAddressInTheSameCall() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(network: .core, source: source)

        viewModel.network = .shielded

        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.fresh("tdash1fresh-a")))
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
        XCTAssertEqual(source.callCount, 1)
    }

    func testWalletOrNetworkChangeBeginsANewSession() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"), .fresh("tdash1fresh-b"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()

        viewModel.handleWalletOrEnvironmentChange()

        XCTAssertEqual(source.callCount, 2)
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-b", "the old network's address is gone")
    }

    // MARK: - Receipt window (AC-01 paragraph 2, AC-10)

    private static let receipt = ReceiveReceipt(
        id: "shielded-receipt", rail: .shielded, amountDuffs: 1_000,
        receivedAt: Date(timeIntervalSince1970: 1_800_000_000), memo: nil, transactionId: nil, coreStatus: nil)

    func testGainOfFocusWhileAReceiptIsShownChangesNothing() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()
        viewModel.acceptReceipt(Self.receipt)

        viewModel.beginReceiveSession()

        XCTAssertEqual(viewModel.receipt, Self.receipt, "the receipt stays")
        XCTAssertEqual(source.callCount, 1, "no new session, no new address")
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.fresh("tdash1fresh-a")))
    }

    func testReceiveAnotherClearsTheReceiptAndBeginsASession() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"), .fresh("tdash1fresh-b"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()
        viewModel.acceptReceipt(Self.receipt)

        viewModel.receiveAnother()

        XCTAssertNil(viewModel.receipt)
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.fresh("tdash1fresh-b")))
    }

    func testDoneEndsTheReceiptWithoutANewSession() async {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()
        viewModel.acceptReceipt(Self.receipt)

        viewModel.finishReceiving()
        await settle()

        XCTAssertNil(viewModel.receipt)
        XCTAssertEqual(source.callCount, 1, "Done begins no session; returning to Receive does")
    }

    func testLeavingReceiveEndsTheSessionAddress() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()

        viewModel.receiveDidDisappear(pushingReceiveStep: false)

        XCTAssertEqual(viewModel.shieldedReceiveState, .idle)
        XCTAssertNil(viewModel.currentAddress)
    }

    func testPushingAReceiveStepKeepsTheAddress() {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(source: source)
        viewModel.beginReceiveSession()

        viewModel.receiveDidDisappear(pushingReceiveStep: true)

        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
    }

    func testShieldedWalletStartingAfterLeavingDerivesNothing() async {
        let source = ScriptedShieldedAddressSource(.notReady)
        let running = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedRunning: running.eraseToAnyPublisher())
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.notReady))

        viewModel.receiveDidDisappear(pushingReceiveStep: false)
        running.send(true)
        await settle()

        XCTAssertEqual(source.callCount, 1, "no address is derived while Receive is away")
    }

    // MARK: - Gains of focus inside the landing

    func testNoShieldedDerivationOffTheReceiveTab() {
        let source = ScriptedShieldedAddressSource()
        let viewModel = makeViewModel(activeTab: .send, source: source)
        viewModel.beginReceiveSession()
        XCTAssertEqual(source.callCount, 0)
    }

    func testOpeningTheReceiveTabBeginsASession() async throws {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let viewModel = makeViewModel(activeTab: .send, source: source)
        viewModel.activeTab = .receive
        try await waitUntil("opening Receive began a session") { source.callCount == 1 }
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-a")
    }

    // MARK: - Receipt window (AC-10)

    /// Receive on screen with a fresh address, the receipt window open and
    /// watching the faked shielded rail. The source answers «a» for this
    /// session and «b» for the next.
    private func watchingViewModel(
        _ wallet: FakeReceiptSources
    ) async throws -> (PaymentsLandingViewModel, ScriptedShieldedAddressSource) {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"), .fresh("tdash1fresh-b"))
        let viewModel = makeViewModel(source: source, receiptSources: wallet.sources(walletId: Self.walletId))
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        viewModel.setReceiveSurfaceVisible(true)
        viewModel.beginReceiveSession()
        try await waitUntil("watching") { viewModel.isWatchingForReceipt }
        return (viewModel, source)
    }

    /// Ends focus, lets a payment land, and returns focus with a new address.
    private func paymentWhileUnfocused(
        _ viewModel: PaymentsLandingViewModel,
        _ wallet: FakeReceiptSources,
        leaving: Bool
    ) {
        viewModel.setReceiveSurfaceVisible(false)
        if leaving { viewModel.receiveDidDisappear(pushingReceiveStep: false) }
        wallet.receive(FakeReceiptSources.receivedItem(2))
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-b")
        viewModel.setReceiveSurfaceVisible(true)
    }

    func testPaymentWhileUnfocusedRaisesItsReceiptWhenFocusReturns() async throws {
        let wallet = FakeReceiptSources()
        wallet.receive(FakeReceiptSources.receivedItem(1))
        let (viewModel, _) = try await watchingViewModel(wallet)
        await settle()
        XCTAssertNil(viewModel.receipt, "a row that existed when Receive opened is not new")

        paymentWhileUnfocused(viewModel, wallet, leaving: false)

        try await waitUntil("receipt raised") { viewModel.receipt != nil }
        XCTAssertEqual(viewModel.receipt?.id, FakeReceiptSources.receivedItem(2).id)
        XCTAssertEqual(viewModel.currentAddress, "tdash1fresh-b", "the address changed")
    }

    func testGainOfFocusDoesNotMoveTheReceiptWindowStart() async throws {
        let wallet = FakeReceiptSources()
        let (viewModel, _) = try await watchingViewModel(wallet)
        XCTAssertEqual(wallet.baselineReads, 1)

        paymentWhileUnfocused(viewModel, wallet, leaving: false)
        try await waitUntil("receipt raised") { viewModel.receipt != nil }

        XCTAssertEqual(wallet.baselineReads, 1, "the window kept the baseline read when Receive opened")
    }

    func testLeavingReceiveEndsTheReceiptWindow() async throws {
        let wallet = FakeReceiptSources()
        let (viewModel, _) = try await watchingViewModel(wallet)

        paymentWhileUnfocused(viewModel, wallet, leaving: true)
        try await waitUntil("a new window is watching") { viewModel.isWatchingForReceipt }
        await settle()

        XCTAssertNil(viewModel.receipt, "a payment that landed while the owner was away is not new")
        XCTAssertEqual(wallet.baselineReads, 2, "returning opened a new window")
    }

    func testLeavingReceiveClearsAShownReceipt() async throws {
        let wallet = FakeReceiptSources()
        let (viewModel, _) = try await watchingViewModel(wallet)
        viewModel.acceptReceipt(Self.receipt)

        viewModel.setReceiveSurfaceVisible(false)
        viewModel.receiveDidDisappear(pushingReceiveStep: false)

        XCTAssertNil(viewModel.receipt)
    }

    func testPushingAReceiveStepKeepsTheReceiptAndTheWindow() async throws {
        let wallet = FakeReceiptSources()
        let (viewModel, _) = try await watchingViewModel(wallet)
        viewModel.acceptReceipt(Self.receipt)

        viewModel.setReceiveSurfaceVisible(false)
        viewModel.receiveDidDisappear(pushingReceiveStep: true)
        viewModel.setReceiveSurfaceVisible(true)
        await settle()

        XCTAssertEqual(viewModel.receipt, Self.receipt, "a pushed receive step is not a leave")
        XCTAssertEqual(wallet.baselineReads, 1, "the window kept its baseline")
    }

    // MARK: - Placeholder retry

    func testNotReadyPlaceholderRetriesWhenShieldedStartsRunning() async throws {
        let source = ScriptedShieldedAddressSource(.notReady, .fresh("tdash1fresh-a"))
        let running = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedRunning: running.eraseToAnyPublisher())
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.notReady))

        running.send(true)

        try await waitUntil("address") { viewModel.currentAddress == "tdash1fresh-a" }
    }

    func testUnavailablePlaceholderRetriesWhenShieldedStartsRunning() async throws {
        let source = ScriptedShieldedAddressSource(.unavailable, .fresh("tdash1fresh-a"))
        let running = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedRunning: running.eraseToAnyPublisher())
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.unavailable))

        running.send(true)

        try await waitUntil("address") { viewModel.currentAddress == "tdash1fresh-a" }
    }

    func testShieldedStartingNeverReplacesAShownAddress() async {
        let source = ScriptedShieldedAddressSource(.fallback("tdash1default"))
        let running = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedRunning: running.eraseToAnyPublisher())
        viewModel.beginReceiveSession()

        running.send(true)
        await settle()

        XCTAssertEqual(source.callCount, 1, "the session keeps its address")
        XCTAssertEqual(viewModel.currentAddress, "tdash1default")
    }

    /// Receive opened before the bind, and the sync start then failed: the
    /// bind alone is enough to show the address, without a new gain of focus.
    func testNotReadyPlaceholderRetriesWhenTheShieldedWalletIsBound() async throws {
        let source = ScriptedShieldedAddressSource(.notReady, .fresh("tdash1fresh-a"))
        let bound = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedBound: bound.eraseToAnyPublisher())
        viewModel.beginReceiveSession()
        XCTAssertEqual(viewModel.shieldedReceiveState, .ready(.notReady))

        bound.send(true)

        try await waitUntil("address") { viewModel.currentAddress == "tdash1fresh-a" }
    }

    func testBindingNeverReplacesAShownAddress() async {
        let source = ScriptedShieldedAddressSource(.fresh("tdash1fresh-a"))
        let bound = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedBound: bound.eraseToAnyPublisher())
        viewModel.beginReceiveSession()

        bound.send(true)
        await settle()

        XCTAssertEqual(source.callCount, 1, "the session keeps its address")
    }

    func testBindingAfterLeavingDerivesNothing() async {
        let source = ScriptedShieldedAddressSource(.notReady)
        let bound = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedBound: bound.eraseToAnyPublisher())
        viewModel.beginReceiveSession()

        viewModel.receiveDidDisappear(pushingReceiveStep: false)
        bound.send(true)
        await settle()

        XCTAssertEqual(source.callCount, 1, "no address is derived while Receive is away")
    }

    func testShieldedStoppingDoesNotRetry() async {
        let source = ScriptedShieldedAddressSource(.notReady)
        let running = PassthroughSubject<Bool, Never>()
        let viewModel = makeViewModel(source: source, shieldedRunning: running.eraseToAnyPublisher())
        viewModel.beginReceiveSession()

        running.send(false)
        await settle()

        XCTAssertEqual(source.callCount, 1)
    }
}
