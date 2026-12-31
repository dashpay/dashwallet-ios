//
//  Created by Roman Chornyi
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
@testable import dashpay
import SwiftDashSDK
import UIKit
import XCTest

/// The coordinator behind every external-send entry point (AC-14, AC-15, AC-20): which screen each entry point opens
/// first, how the screens hand over to one another, and where each outcome leads. The flow, the ViewModels, the
/// parser, the pair policy and the outcome router are the real ones; only the edges are fakes (executor, fee
/// estimator, balances, identity lookup, payment-request fetch, clipboard). The UIKit host and the call sites in
/// PaymentsLanding, MainTabbarController and the ObjC scanner are not covered here.
/// TODO(maestro-flows): cover the UIKit host and those call sites with Maestro UI flows.
@MainActor
final class ExternalSendFlowTests: XCTestCase {
    private typealias Network = WalletEnvironment.NetworkKind

    private let network: Network = .testnet
    private let oneDash: UInt64 = 100_000_000
    private let requestURL = URL(string: "https://merchant.example/pay/abc") ?? URL(fileURLWithPath: "/")

    // MARK: - Fixtures

    private static let hash20 = Data((1 ... 20).map { UInt8($0) })
    private static let p2pkhScript = Data([0x76, 0xa9, 0x14] + hash20 + [0x88, 0xac])

    private var coreAddress: String {
        ScriptAddressCodec.address(forScript: Self.p2pkhScript, network: .testnet) ?? ""
    }

    private var mainnetCoreAddress: String {
        ScriptAddressCodec.address(forScript: Self.p2pkhScript, network: .mainnet) ?? ""
    }

    private var identityID: String {
        ScriptAddressCodec.base58Encode(Data((1 ... 32).map { UInt8($0 * 3) })) ?? ""
    }

    // DIP-0018 bech32m Platform (0xb0 + 20-byte hash) and Shielded (0x10 + 43 Orchard bytes), as in
    // DestinationParserTests.
    private var platformAddress: String {
        Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false), data: Data([0xb0] + Array(repeating: 0x02, count: 20)))
            ?? ""
    }

    private var shieldedAddress: String {
        Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: false), data: Data([0x10] + Array(repeating: 0x07, count: 43)))
            ?? ""
    }

    private let alice = "alice"

    private var foundRecipient: IdentityRecipient {
        IdentityRecipient(id: identityID, username: alice, isOwnCurrentIdentity: false)
    }

    private func coreDestination(amountDuffs: UInt64? = nil, requestURL: URL? = nil) -> Destination {
        Destination(type: .coreAddress, text: coreAddress, amountDuffs: amountDuffs, paymentRequestURL: requestURL)
    }

    private let requestExpired = ExternalSendFlow.RequestFailure(
        title: "Couldn't make payment", message: "Request expired")

    private var paymentRequestDestination: Destination {
        Destination(type: .paymentRequest, text: "", paymentRequestURL: requestURL)
    }

    private struct Harness {
        let flow: ExternalSendFlow
        let executor: FakeExecutor
        let estimator: FakeEstimator
        let lookup: FakeLookup
        let fetcher: FakePaymentRequests
        let clipboard: FakeClipboard
        let balances: FakeBalances
        /// Shielded's and Identity Shielded's state: their reads and readable events.
        let states: ShieldedSourceStates
        let identity: FakeCurrentIdentity
        let restoreSync: RestoreSyncState
        let finishes: FinishLog
    }

    /// What the restored wallet's initial-sync gate answers when read.
    private final class RestoreSyncState {
        var isRunning = false
    }

    private final class FinishLog {
        var all: [ExternalSendFlow.Finish] = []
        var requestFailures: [ExternalSendFlow.RequestFailure] = []
    }

    private func makeHarness(
        balances: [SendSource: UInt64]? = nil, fetchResult: Result<PaymentRequestDetails, Error>? = nil,
        executor customExecutor: ExternalSendExecuting? = nil, lockResumer: HeldAssetLockResuming? = nil,
        proverWarmUp: ShieldedProverWarmUp? = nil, maxPlanner: SendMaxPlanning = FakeMaxPlanner()
    ) -> Harness {
        let table = balances ?? [.core: 5 * oneDash, .shielded: 3 * oneDash, .platform: 2 * oneDash]
        let states = ShieldedSourceStates(
            shieldedDuffs: table[.shielded], identityShieldedDuffs: table[.identityShielded])
        let fakeBalances = FakeBalances(values: table, states: states)
        let executor = FakeExecutor()
        let estimator = FakeEstimator()
        let lookup = FakeLookup()
        let fetcher = FakePaymentRequests()
        let clipboard = FakeClipboard()
        let identity = FakeCurrentIdentity()
        let restoreSync = RestoreSyncState()
        if let fetchResult { fetcher.result = fetchResult }
        let flow = ExternalSendFlow(
            network: network, identityLookup: lookup, executor: customExecutor ?? executor, balances: fakeBalances,
            feeEstimator: estimator, maxPlanner: maxPlanner, converter: FakeConverter(),
            currentIdentity: identity, paymentRequests: fetcher, clipboard: clipboard,
            initialRestoreSync: Just(false).eraseToAnyPublisher(),
            initialRestoreSyncNow: { restoreSync.isRunning }, lockResumer: lockResumer ?? FakeLockResumer(),
            proverWarmUp: proverWarmUp ?? ShieldedProverWarmUp(
                isHostReady: { false }, shieldedCredits: { nil }, isProverReady: { true }, build: {}, log: { _ in }),
            contactPlanChecks: FakeContactPlanChecks(), contactSmallestFee: { 114_140_001 },
            sourceReadability: states.readability)
        let log = FinishLog()
        flow.onFinish = { log.all.append($0) }
        flow.onRequestFailed = { log.requestFailures.append($0) }
        return Harness(flow: flow, executor: executor, estimator: estimator, lookup: lookup, fetcher: fetcher,
                       clipboard: clipboard, balances: fakeBalances, states: states, identity: identity,
                       restoreSync: restoreSync,
                       finishes: log)
    }

    // MARK: - Shielded prover warm-up

    func testOpeningTheFlowWithShieldedMoneyBuildsTheProverKeyOnceAcrossOpens() async {
        let prover = ShieldedProverWarmUpTests.FakeProver()
        var release: CheckedContinuation<Void, Never>?
        prover.suspension = { await withCheckedContinuation { release = $0 } }
        let warmUp = prover.warmUp()

        makeHarness(proverWarmUp: warmUp).flow.start()
        while release == nil { await Task.yield() }
        makeHarness(proverWarmUp: warmUp).flow.start(pinned: .core)
        XCTAssertEqual(prover.builds, 1, "a second open while the build runs starts none")

        release?.resume()
        while !prover.ready { await Task.yield() }
        makeHarness(proverWarmUp: warmUp).flow.start()
        XCTAssertEqual(prover.builds, 1, "an open after the build starts none")
    }

    func testOpeningTheFlowBuildsNothingWhenTheKeyIsBuiltOrShieldedIsEmpty() async {
        let prover = ShieldedProverWarmUpTests.FakeProver()
        prover.ready = true
        makeHarness(proverWarmUp: prover.warmUp()).flow.start()

        prover.ready = false
        prover.shieldedCredits = 0
        makeHarness(proverWarmUp: prover.warmUp()).flow.start()

        await Task.yield()
        XCTAssertEqual(prover.builds, 0)
        XCTAssertTrue(prover.lines.isEmpty)
    }

    private func details(amount: UInt64? = nil, isSecure: Bool = false) -> PaymentRequestDetails {
        PaymentRequestDetails(address: coreAddress, confirmation: .fixture(
            address: coreAddress, amount: amount ?? oneDash * 3 / 2, isSecure: isSecure))
    }

    /// The real executor over a fake BIP70 send seam.
    private func executor(paymentRequestSend: FakePaymentRequestSend) -> ExternalSendExecutor {
        ExternalSendExecutor(
            paymentRequestSend: paymentRequestSend,
            balances: FakeBalances(values: [.core: 5 * oneDash]), prompt: AllowingPrompt(), logOutcome: { _, _ in },
            paymentNetwork: { .testnet })
    }

    /// Opens Send for a Core address and enters `amount` duffs, so Continue is enabled.
    private func openSend(_ harness: Harness, pinned: SendSource? = nil, address: String? = nil,
                          amount: String = "1") async throws -> SendAmountViewModel {
        if let pinned { harness.flow.start(pinned: pinned) } else { harness.flow.start() }
        harness.flow.addressViewModel?.setText(address ?? coreAddress)
        await harness.flow.addressViewModel?.continueTapped()
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        await send.setAmountText(amount)
        return send
    }

    private func openConfirm(_ harness: Harness, pinned: SendSource? = nil) async throws -> ConfirmViewModel {
        let send = try await openSend(harness, pinned: pinned)
        await send.proceed()
        return try XCTUnwrap(harness.flow.confirmViewModel)
    }

    private func confirmThroughTheFlow(_ harness: Harness) async throws -> ConfirmViewModel? {
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        await send.proceed()
        return harness.flow.confirmViewModel
    }

    /// Reads `text` into a scan input the way the scanner and the link entry do, and opens the flow with it. False
    /// when the text is not valid here and nothing opened.
    @discardableResult
    private func scan(_ harness: Harness, _ text: String, prefetched: PaymentRequestDetails? = nil,
                      openedByApp: Bool = false, requestCleared: Bool = false) async -> Bool {
        guard let input = ScanInput(text: text, network: network, prefetched: prefetched, openedByApp: openedByApp,
                                    requestCleared: requestCleared) else { return false }
        await harness.flow.open(input)?.value
        return true
    }

    private func scanInput(_ text: String, openedByApp: Bool = false, requestCleared: Bool = false) -> ScanInput? {
        ScanInput(text: text, network: network, openedByApp: openedByApp, requestCleared: requestCleared)
    }

    private func eventually(_ condition: @autoclosure () -> Bool, _ message: String = "condition not met",
                            file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0 ..< 500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail(message, file: file, line: line)
    }

    // MARK: - Entry points: first screen

    func testStartOpensTheAddressScreenWithNothingPinned() {
        let harness = makeHarness()

        harness.flow.start()

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertNotNil(harness.flow.addressViewModel)
        XCTAssertNil(harness.flow.sendViewModel)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    func testStartNeverReadsTheClipboard() async throws {
        let harness = makeHarness()

        _ = try await openSend(harness)

        XCTAssertEqual(harness.clipboard.readCount, 0, "the clipboard is read only on the Show clipboard tap")
    }

    func testStartPinnedOpensAddressAndCarriesThePinIntoSend() async throws {
        let harness = makeHarness()

        let send = try await openSend(harness, pinned: .platform)

        XCTAssertEqual(send.source, .platform)
        XCTAssertNil(send.sourceChangedNotice)
        XCTAssertEqual(harness.flow.step, .send)
    }

    func testStartPinnedShowsAddressFirst() {
        let harness = makeHarness()

        harness.flow.start(pinned: .shielded)

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertNil(harness.flow.sendViewModel)
    }

    func testPinnedSourceThatCannotPayIsReplacedWithTheStartingSourceAndANote() async throws {
        let harness = makeHarness(fetchResult: .success(details()))

        harness.flow.start(pinned: .platform)
        await harness.flow.start(destination: paymentRequestDestination)
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(send.source, .core, "a payment request is payable from Core only")
        XCTAssertNotNil(send.sourceChangedNotice)
    }

    func testStartWithAScannedCoreDestinationOpensSendDirectly() async throws {
        let harness = makeHarness()

        await harness.flow.start(destination: coreDestination())

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertNotNil(harness.flow.sendViewModel)
        XCTAssertEqual(harness.fetcher.fetched, [])
    }

    /// MO-1239 AC-1: opening Send touches nothing; the From row's tap locks Send's source as it lands, before the
    /// picker's Task runs, and the picker's step locks it too (`step.didSet`).
    func testTheFromTapAndThePickerLockTheSource() async throws {
        let harness = makeHarness()
        await harness.flow.start(destination: coreDestination())
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        XCTAssertNil(send.sourceLock, "opening Send is no touch")
        harness.flow.selectSourceTapped()
        XCTAssertEqual(send.sourceLock, .sourcePicker, "locked before the picker's Task")

        let other = makeHarness()
        await other.flow.start(destination: coreDestination())
        let otherSend = try XCTUnwrap(other.flow.sendViewModel)
        await other.flow.showSelectSource()
        XCTAssertEqual(other.flow.step, .selectSource)
        XCTAssertEqual(otherSend.sourceLock, .sourcePicker, "the picker's step locks")
    }

    func testStartWithAnIdentityIDOpensAddressCheckingBeforeSend() async throws {
        let harness = makeHarness()
        harness.lookup.suspends = true
        let destination = Destination(type: .identityID, text: identityID)

        let opening = Task { await harness.flow.start(destination: destination) }
        await eventually(harness.flow.addressViewModel?.state == .checking, "Address never reached checking")

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertNil(harness.flow.sendViewModel)

        harness.lookup.resume(.found(foundRecipient))
        await opening.value
        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertEqual(harness.flow.sendViewModel?.recipientName, alice)
    }

    func testAnIdentityIDThatIsNotFoundStaysOnAddress() async throws {
        let harness = makeHarness()
        harness.lookup.results = [.notFound]

        await harness.flow.start(destination: Destination(type: .identityID, text: identityID))

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertEqual(harness.flow.addressViewModel?.state, .notFound)
        XCTAssertNil(harness.flow.sendViewModel)
    }

    // MARK: - Scan and dash: link (AC-02, AC-15)

    func testAScannedTextThatIsNotValidHereNeverOpensTheFlow() async {
        let harness = makeHarness()

        let accepted = await scan(harness, "not an address")

        XCTAssertFalse(accepted, "the scanner stays open to scan again")
        XCTAssertNil(harness.flow.step)
        XCTAssertNil(harness.flow.sendViewModel)
    }

    /// The host reads a scan or link into one input before it is presented, so an invalid one never shows an empty
    /// Address that a dismiss during the presentation would leave behind; the flow opens that same input.
    func testTheScanInputTheHostChecksBeforePresentingIsTheOneTheFlowOpens() {
        let harness = makeHarness()

        XCTAssertNil(scanInput("not an address"))
        XCTAssertNil(scanInput(mainnetCoreAddress))
        XCTAssertNil(scanInput("ftp://merchant.example/pay/1"))
        XCTAssertEqual(scanInput(coreAddress)?.destination.type, .coreAddress)
        XCTAssertEqual(scanInput("dash:\(coreAddress)?amount=1")?.destination.amountDuffs, oneDash)
        let request = scanInput(requestURL.absoluteString)?.destination
        XCTAssertEqual(request?.type, .paymentRequest)
        XCTAssertEqual(request?.paymentRequestURL, requestURL)
        XCTAssertNil(harness.flow.step, "checking opens nothing")
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    func testAScannedAddressOfAnotherNetworkNeverOpensSend() async {
        let harness = makeHarness()

        let accepted = await scan(harness, mainnetCoreAddress)
        let linkAccepted = await scan(harness, "dash:\(mainnetCoreAddress)?amount=1")

        XCTAssertFalse(accepted)
        XCTAssertFalse(linkAccepted)
        XCTAssertNil(harness.flow.step)
        XCTAssertNil(harness.flow.sendViewModel)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    func testAScannedCoreAddressOpensSend() async {
        let harness = makeHarness()

        let accepted = await scan(harness, coreAddress)

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.flow.step, .send)
    }

    func testAScannedDashLinkFillsInTheAddressAndItsAmount() async throws {
        let harness = makeHarness()

        let accepted = await scan(harness, "dash:\(coreAddress)?amount=1.5")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2)
        XCTAssertFalse(send.isAmountLocked, "a plain link's amount can be edited")
    }

    func testAScannedIdentityIDGoesThroughAddressChecking() async {
        let harness = makeHarness()
        harness.lookup.results = [.found(foundRecipient)]

        let accepted = await scan(harness, identityID)

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.lookup.lookedUp, [identityID])
        XCTAssertEqual(harness.flow.step, .send)
    }

    // dashpay/dashwallet-ios#1383: a payment request made by Receive on Platform, Shielded or Identity opens Send
    // with its recipient and its amount, scanned or opened by another app alike.

    func testAPlatformOrShieldedLinkOpensSendWithItsAmount() async throws {
        for (address, typeText) in [(platformAddress, "Platform address"), (shieldedAddress, "Shielded address")] {
            for openedByApp in [false, true] {
                let harness = makeHarness()

                let accepted = await scan(harness, "dash:\(address)?amount=1.5", openedByApp: openedByApp)
                let send = try XCTUnwrap(harness.flow.sendViewModel, typeText)
                await send.load()

                XCTAssertTrue(accepted)
                XCTAssertEqual(harness.flow.step, .send)
                XCTAssertEqual(send.destinationTypeText, typeText)
                XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2, "\(typeText), opened by app: \(openedByApp)")
                XCTAssertFalse(send.isAmountLocked)
            }
        }
    }

    func testAnIdentityLinkIsCheckedAndOpensSendWithItsRecipientAndAmount() async throws {
        for openedByApp in [false, true] {
            let harness = makeHarness()
            harness.lookup.results = [.found(foundRecipient)]

            let accepted = await scan(harness, "dash:\(identityID)?amount=0.1", openedByApp: openedByApp)
            let send = try XCTUnwrap(harness.flow.sendViewModel)
            await send.load()

            XCTAssertTrue(accepted)
            XCTAssertEqual(harness.lookup.lookedUp, [identityID], "the recipient is checked as a typed Identity ID is")
            XCTAssertEqual(harness.flow.step, .send)
            XCTAssertEqual(send.destinationTypeText, "Identity")
            XCTAssertEqual(send.recipientName, alice)
            XCTAssertEqual(send.amountDuffs, oneDash / 10, "opened by app: \(openedByApp)")
        }
    }

    /// The amount screen's title never takes an identity link's label: an unnamed identity shows its type.
    func testAnIdentityLinksLabelIsNotTheRecipientsTitle() async throws {
        let harness = makeHarness()
        harness.lookup.results = [.found(IdentityRecipient(id: identityID, username: nil, isOwnCurrentIdentity: false))]

        _ = await scan(harness, "dash:\(identityID)?label=Your%20identity&message=Mine", openedByApp: false)
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertNil(send.destinationLabel)
        XCTAssertEqual(send.destinationNote, "Unverified note: Mine")
    }

    func testAnIdentityLinkWithoutAnAmountOpensSendWithNoAmount() async throws {
        let harness = makeHarness()
        harness.lookup.results = [.found(foundRecipient)]

        let accepted = await scan(harness, "dash:\(identityID)")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.lookup.lookedUp, [identityID])
        XCTAssertEqual(send.amountDuffs, 0)
    }

    func testAnIdentityLinkTheHostChecksBeforePresentingIsAccepted() {
        let harness = makeHarness()

        let input = scanInput("dash:\(identityID)?amount=0.1", openedByApp: true)
        let destination = input?.destination

        XCTAssertEqual(destination?.type, .identityID)
        XCTAssertEqual(destination?.amountDuffs, oneDash / 10)
    }

    /// An app opens the wallet with the router's `dash:` link: a raw `dashwallet://pay=` link handed as one is no
    /// payment, so its `sender` is never taken for a callback. Scanned, the same link pays its address, with no sender.
    func testARawWalletPayLinkHandedByAnAppIsNotAPayment() {
        XCTAssertNil(scanInput("dashwallet://pay=\(coreAddress)&sender=shop.app", openedByApp: true))
        let scanned = scanInput("dashwallet://pay=\(coreAddress)&sender=shop.app")
        XCTAssertEqual(scanned?.destination.text, coreAddress)
        XCTAssertNil(scanned?.destination.callbackScheme)
    }

    // MARK: - Payment request (the existing BIP70 fetch)

    func testAPaymentRequestIsFetchedAndSendOpensLockedToTheFetchedAmount() async throws {
        let harness = makeHarness(fetchResult: .success(details()))

        let accepted = await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.fetcher.fetched, [requestURL])
        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertTrue(send.isAmountLocked)
        XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2)
        XCTAssertEqual(send.source, .core)
        XCTAssertEqual(send.shortAddress, SendAmountViewModel.shortAddress(of: coreDestination()))
        XCTAssertEqual(send.toCardTrailingText, send.shortAddress, "an address keeps its short form as trailing text")
        XCTAssertNil(send.toCardSubtitle)
    }

    /// The scanner's own fetch failed and it cleared the request: the flow opens the code's Core address with its
    /// amount, label and message, and does not fetch the request again.
    func testACodeWhoseRequestTheScannerClearedOpensItsCoreAddressWithoutFetching() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        let link = "dash:\(coreAddress)?amount=1&label=Coffee%20Shop&message=Table%204&r=\(requestURL.absoluteString)"

        let accepted = await scan(harness, link, requestCleared: true)
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertTrue(harness.fetcher.fetched.isEmpty, "the request is not fetched again")
        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertFalse(send.isAmountLocked)
        XCTAssertEqual(send.source, .core)
        XCTAssertEqual(send.destinationLabel, "Unverified recipient: Coffee Shop")
        XCTAssertEqual(send.destinationNote, "Unverified note: Table 4")
    }

    func testACodeWithOnlyARequestIsNotValidOnceTheRequestIsCleared() async {
        let harness = makeHarness(fetchResult: .success(details()))
        let link = "dash:?r=\(requestURL.absoluteString)"
        XCTAssertNil(scanInput(link, requestCleared: true))
        XCTAssertNotNil(scanInput(link))
    }

    /// The scanner states that its own fetch failed and it cleared the code's request; the input takes that from the
    /// scanner's typed input instead of reading the code's text again, and the flow does not fetch the request.
    func testTheScannersClearedRequestIsHonouredFromItsInputWithoutReparsing() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        let link = "dash:\(coreAddress)?amount=1&r=\(requestURL.absoluteString)"
        let paymentInput = DWPaymentInput(source: .scanQR)
        paymentInput.attachParsedURI(ParsedPaymentURI.parse(paymentString: link).byClearingRequestURL())
        paymentInput.requestCleared = true

        let input = try XCTUnwrap(ScanInput(paymentInput, network: network))
        await harness.flow.open(input)?.value
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(input.requestCleared)
        XCTAssertFalse(input.openedByApp)
        XCTAssertNil(input.destination.paymentRequestURL)
        XCTAssertTrue(harness.fetcher.fetched.isEmpty, "the request is not fetched again")
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertFalse(send.isAmountLocked)
    }

    /// A request the scanner fetched and verified rides in the same input, so the flow does not fetch it again.
    func testTheScannersFetchedRequestRidesInItsInput() async throws {
        let harness = makeHarness()
        let link = "dash:?r=\(requestURL.absoluteString)"
        let paymentInput = DWPaymentInput(source: .scanQR)
        paymentInput.attachParsedURI(ParsedPaymentURI.parse(paymentString: link))

        let input = try XCTUnwrap(ScanInput(paymentInput, network: network))

        XCTAssertFalse(input.requestCleared)
        XCTAssertEqual(input.destination.paymentRequestURL, requestURL)
        XCTAssertNil(input.prefetched, "nothing fetched yet: no confirmation on the scanner's input")
    }

    /// A scanner input with nothing payable builds no input: the host presents nothing and shows the alert.
    func testAScannerInputWithNothingParsedBuildsNoInput() {
        XCTAssertNil(ScanInput(DWPaymentInput(source: .scanQR), network: network))
        XCTAssertNil(scanInput("not an address"))
    }

    /// A dash: link another app opened is read once with `openedByApp`, so its callback scheme is kept.
    func testALinkAnotherAppOpenedIsReadOnceAsOpenedByApp() throws {
        let url = try XCTUnwrap(URL(string: "dash:?r=\(requestURL.absoluteString)&sender=merchantapp"))

        let input = try XCTUnwrap(ScanInput(link: url, network: network))

        XCTAssertTrue(input.openedByApp)
        XCTAssertEqual(input.destination.callbackScheme, "merchantapp")
    }

    /// The old Send showed the merchant with 🔒 when the request's signature verified, and the memo (AC-15).
    func testAVerifiedPaymentRequestShowsTheMerchantWithTheLockAndTheMemo() async throws {
        let harness = makeHarness(fetchResult: .success(details(isSecure: true)))
        _ = await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(send.destinationLabel, "🔒 Merchant")
        XCTAssertEqual(send.destinationNote, "Order 7")
    }

    /// An unsigned request's name and note are its issuer's own text, labelled as the old confirm screen labels them
    /// (`BIP70InteractivePolicy`), and the label shows when the request names no one.
    func testAnUnsignedPaymentRequestShowsItsNameAndNoteAsUnverified() async throws {
        let harness = makeHarness(fetchResult: .success(details(isSecure: false)))
        _ = await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(send.destinationLabel, "Unverified recipient: Merchant")
        XCTAssertEqual(send.destinationNote, "Unverified note: Order 7")

        let unnamed = PaymentRequestDetails(address: coreAddress, confirmation: .fixture(
            address: coreAddress, amount: oneDash, merchantName: nil, memo: nil, isSecure: false))
        let unnamedHarness = makeHarness(fetchResult: .success(unnamed))
        _ = await scan(unnamedHarness, "dash:?r=\(requestURL.absoluteString)")
        let unnamedSend = try XCTUnwrap(unnamedHarness.flow.sendViewModel)
        await unnamedSend.load()

        XCTAssertEqual(unnamedSend.destinationLabel, "Unverified recipient")
        XCTAssertNil(unnamedSend.destinationNote)
    }

    func testALinksLabelAndMessageAreShownOnSend() async throws {
        let harness = makeHarness()
        _ = await scan(harness, "dash:\(coreAddress)?amount=1&label=Coffee%20Shop&message=Table%204")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(send.destinationLabel, "Unverified recipient: Coffee Shop")
        XCTAssertEqual(send.destinationNote, "Unverified note: Table 4")
    }

    /// An Identity ID with no username: the link's `label=` never fills the To title, so it cannot pass for a
    /// looked-up DashPay name on Send (an identity is named only by Platform or by the wallet).
    func testAnIdentityLinksLabelNeverPassesForAUsername() async throws {
        let harness = makeHarness()
        harness.lookup.results = [.found(IdentityRecipient(id: identityID, username: nil, isOwnCurrentIdentity: false))]
        await scan(harness, "dash:\(identityID)?amount=1&label=bob")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertNil(send.recipientName)
        XCTAssertNil(send.destinationLabel)
    }

    /// An unsigned link cannot pass itself off as a verified merchant: its label and message are sanitized the way
    /// the old Send does, so a leading 🔒 shows as its name and only a verified request gets the lock.
    /// The To title has no line limit: a long label is cut after it is spelled out, marked unverified still.
    func testALongLinkLabelIsCutToATitlesLength() throws {
        let exact = String(repeating: "a", count: SendAmountViewModel.labelMaxLength)
        XCTAssertEqual(SendAmountViewModel.label(of: Destination(type: .coreAddress, text: coreAddress, label: exact)),
                       "Unverified recipient: " + exact, "a label of exactly the limit is kept whole")
        let a38 = String(repeating: "a", count: 38), a39 = String(repeating: "a", count: 39)
        for label in [exact + "a", String(repeating: "a", count: 100), String(repeating: "🙂", count: 40),
                      "👨‍👩‍👧 Shop", a38 + "🙂🙂", a39 + "🙂🙂", "Ü" + String(repeating: "a", count: 50),
                      "\\N{" + String(repeating: "a", count: 300) + "}", "\u{FBF9}\u{FBF9}"] {
            let destination = Destination(type: .coreAddress, text: coreAddress, label: label)
            let shown = try XCTUnwrap(SendAmountViewModel.label(of: destination))
            XCTAssertTrue(shown.hasPrefix("Unverified recipient: "), shown)
            XCTAssertLessThanOrEqual(shown.count, "Unverified recipient: ".count + SendAmountViewModel.labelMaxLength + 3,
                                     shown)
            XCTAssertTrue(shown.hasSuffix("..."), shown)
            XCTAssertGreaterThan(shown.count, "Unverified recipient: ...".count, "something of the label shows")
            let body = shown.dropLast(3)
            XCTAssertFalse(body.hasSuffix("\\") || body.hasSuffix("\\N"), "never ends inside an opener: \(shown)")
        }
    }

    /// An unsigned request's merchant name is the issuer's text too: cut like a label; a signed one stays whole.
    func testAnUnsignedRequestsLongNameIsCutAndASignedOneIsNot() {
        let long = String(repeating: "m", count: 100)
        let unsigned = Destination(type: .paymentRequest, text: coreAddress, verifiedRequest: .fixture(
            address: coreAddress, amount: oneDash, merchantName: long, isSecure: false))
        XCTAssertEqual(SendAmountViewModel.label(of: unsigned),
                       "Unverified recipient: " + String(repeating: "m", count: SendAmountViewModel.labelMaxLength) + "...")
        let signed = Destination(type: .paymentRequest, text: coreAddress, isVerifiedMerchant: true,
                                 verifiedRequest: .fixture(address: coreAddress, amount: oneDash, merchantName: long,
                                                           isSecure: true))
        XCTAssertEqual(SendAmountViewModel.label(of: signed), "🔒 " + long)
    }

    func testALinksLabelStartingWithTheLockIsSanitizedAndNeverLooksVerified() async throws {
        let harness = makeHarness()
        await scan(
            harness, "dash:\(coreAddress)?amount=1&label=%F0%9F%94%92%20Amazon&message=%F0%9F%94%92%20Paid")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(send.destinationLabel, "Unverified recipient: \\N{LOCK} Amazon")
        XCTAssertEqual(send.destinationNote, "Unverified note: \\N{LOCK} Paid")
    }

    // MARK: - One scan acceptance

    func testTheAddressScannerAcceptsABIP73PaymentRequestURL() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.flow.start()

        let accepted = await scan(harness, requestURL.absoluteString)

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.fetcher.fetched, [requestURL])
        XCTAssertEqual(harness.flow.step, .send)
    }

    func testTheAddressScannerAcceptsADashwalletPayLink() async throws {
        let harness = makeHarness()
        harness.flow.start()

        let accepted = await scan(harness, "dashwallet://pay=\(coreAddress)&amount=1&sender=shop.app")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertEqual(send.shortAddress, SendAmountViewModel.shortAddress(of: coreDestination()))
        XCTAssertEqual(send.amountDuffs, oneDash)
    }

    /// The QR scanner accepts an Identity ID in a `dashwallet://pay=` link, as `parse(paymentString:)` reads it.
    func testTheScannerTakesAnIdentityIDInADashwalletPayLink() {
        XCTAssertTrue(ParsedPaymentURI.isIdentityID(string: identityID))
        XCTAssertTrue(ParsedPaymentURI.isIdentityID(string: "dashwallet://pay=\(identityID)&sender=shop.app"))
        XCTAssertFalse(ParsedPaymentURI.isIdentityID(string: "dashwallet://pay=\(coreAddress)&sender=shop.app"))
    }

    /// Runs `body` with the wallet on `network`, as the in-app switch leaves it, and puts the stored selection back.
    /// The scanner's verdicts read the wallet's network; a clean test host is on mainnet.
    private func onNetwork(_ network: WalletEnvironment.NetworkKind, _ body: () throws -> Void) rethrows {
        let restore = putHost(on: network)
        defer { restore() }
        try body()
    }

    /// Puts the test host on `network` (`WalletEnvironment.networkKind`); the returned closure puts it back.
    private func putHost(on network: WalletEnvironment.NetworkKind) -> () -> Void {
        let key = WalletEnvironment.currentChainTypeKey
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: key)
        defaults.set(network.rawValue, forKey: key)
        return {
            if let stored { defaults.set(stored, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    /// O66: the scanner fetches a payment request only for a Core address or a request with no address; an Identity
    /// link carrying `r=`, which the new Send rejects, never contacts its merchant. O78: on the network the fixture's
    /// address belongs to; on another network that address is not fetched for, an address-less request still is.
    func testTheScannerPrefetchesOnlyARequestTheSendHonors() {
        onNetwork(.testnet) { assertTheScannerPrefetchesOnlyARequestTheSendHonors() }
        onNetwork(.mainnet) {
            let request = requestURL.absoluteString
            XCTAssertFalse(ParsedPaymentURI.parse(paymentString: "dash:\(coreAddress)?r=\(request)").prefetchesPaymentRequest)
            XCTAssertTrue(ParsedPaymentURI.parse(paymentString: "dash:?r=\(request)").prefetchesPaymentRequest)
        }
    }

    private func assertTheScannerPrefetchesOnlyARequestTheSendHonors() {
        let request = requestURL.absoluteString
        XCTAssertTrue(ParsedPaymentURI.parse(paymentString: "dash:\(coreAddress)?r=\(request)").prefetchesPaymentRequest)
        XCTAssertTrue(ParsedPaymentURI.parse(paymentString: "dash:?r=\(request)").prefetchesPaymentRequest)
        XCTAssertTrue(ParsedPaymentURI.parse(paymentString: request).prefetchesPaymentRequest)
        XCTAssertFalse(ParsedPaymentURI.parse(paymentString: "dash:\(identityID)?r=\(request)").prefetchesPaymentRequest)
        XCTAssertFalse(ParsedPaymentURI.parse(paymentString: "dash:\(coreAddress)").prefetchesPaymentRequest)
        // The same request named in `r` and `req-r` is one request.
        XCTAssertTrue(ParsedPaymentURI.parse(paymentString: "dash:\(coreAddress)?r=\(request)&req-r=\(request)")
            .prefetchesPaymentRequest)
        // A link the new Send rejects, a request it would not fetch and another coin's link are not fetched either.
        for link in ["dash:\(coreAddress)?r=\(request)&req-r=https://merchant.example/other", "dash:\(coreAddress)?r=\(request)&req-user=bob",
                     "dash:\(coreAddress)?r=\(request)&req-sender=shopapp", "dash:\(coreAddress)?r=ftp://merchant.example/pr",
                     "bitcoin:?r=\(request)", "bitcoin:\(coreAddress)?r=\(request)"] {
            XCTAssertFalse(ParsedPaymentURI.parse(paymentString: link).prefetchesPaymentRequest, link)
        }
    }

    /// O73: a scanned merchant invoice whose optional amount is malformed is paid as the merchant's request, at the
    /// request's amount; when the scanner's fetch failed, the code's own address is not paid instead.
    func testAScannedInvoiceWithAMalformedOptionalAmountIsPaidAsItsRequest() async throws {
        let invoice = "dash:\(coreAddress)?amount=abc&r=\(requestURL.absoluteString)"
        let harness = makeHarness()

        let accepted = await scan(harness, invoice, prefetched: details(isSecure: true))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertTrue(send.isAmountLocked)
        XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2)
        let cleared = try XCTUnwrap(scanInput(invoice, requestCleared: true))
        XCTAssertEqual(cleared.destination.paymentRequestURL, requestURL, "the request is fetched again, not dropped")
        XCTAssertTrue(cleared.destination.isPaymentRequestRequired)
    }

    func testARequestTheScannerAlreadyFetchedIsNotFetchedAgain() async throws {
        let harness = makeHarness()

        let accepted = await scan(
            harness, "dash:?r=\(requestURL.absoluteString)", prefetched: details(isSecure: true))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertTrue(harness.fetcher.fetched.isEmpty)
        XCTAssertTrue(send.isAmountLocked)
        XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2)
        XCTAssertEqual(send.destinationLabel, "🔒 Merchant")
    }

    func testAddressShowsCheckingWhileARequestIsFetchedAndASecondScanStartsNothing() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.fetcher.holds = true
        harness.flow.start()

        let first = Task { await scan(harness, "dash:?r=\(requestURL.absoluteString)") }
        for _ in 0 ..< 200 where !harness.fetcher.isHolding { await Task.yield() }
        XCTAssertTrue(harness.fetcher.isHolding)
        XCTAssertEqual(harness.flow.addressViewModel?.state, .checking)

        let second = await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        XCTAssertTrue(second, "ignored, not refused: no invalid-address alert for it")
        XCTAssertEqual(harness.fetcher.fetched.count, 1, "a scan while one is starting starts nothing")

        harness.fetcher.release()
        let accepted = await first.value
        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.fetcher.fetched, [requestURL], "fetched once")
        XCTAssertEqual(harness.flow.step, .send)
    }

    /// Closing Address while a scanned request is fetched: the late answer opens no Send.
    func testAScannedRequestFetchedAfterAddressClosedOpensNothing() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.fetcher.holds = true
        harness.flow.start()

        let scanning = Task { await scan(harness, "dash:?r=\(requestURL.absoluteString)") }
        for _ in 0 ..< 200 where !harness.fetcher.isHolding { await Task.yield() }
        XCTAssertTrue(harness.fetcher.isHolding)
        harness.flow.backFromAddress()

        harness.fetcher.release()
        _ = await scanning.value
        XCTAssertNil(harness.flow.sendViewModel, "no Send opened after Address closed")
        XCTAssertNotEqual(harness.flow.step, .send)
    }

    /// BIP73: the current scanner fetches a payment-request URL scanned whole; only the scan path accepts it.
    func testAScannedBarePaymentRequestURLIsFetchedLikeADashLink() async throws {
        let harness = makeHarness(fetchResult: .success(details()))

        let accepted = await scan(harness, " \(requestURL.absoluteString)\n")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.fetcher.fetched, [requestURL])
        XCTAssertTrue(send.isAmountLocked)
        XCTAssertEqual(send.amountDuffs, oneDash * 3 / 2)
    }

    func testAScannedURLThatIsNotHTTPIsRejected() async {
        let harness = makeHarness(fetchResult: .success(details()))

        let accepted = await scan(harness, "ftp://merchant.example/pr")

        XCTAssertFalse(accepted)
        XCTAssertTrue(harness.fetcher.fetched.isEmpty)
        XCTAssertNil(harness.flow.sendViewModel)
    }

    func testACoreLinkWithARequestURLIsFetchedToo() async throws {
        let harness = makeHarness(fetchResult: .success(details(amount: 2 * oneDash)))

        await harness.flow.start(destination: coreDestination(amountDuffs: oneDash, requestURL: requestURL))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(harness.fetcher.fetched, [requestURL])
        XCTAssertTrue(send.isAmountLocked)
        XCTAssertEqual(send.amountDuffs, 2 * oneDash, "the merchant's amount wins over the link's")
    }

    func testAFailedFetchWithoutAFallbackAddressShowsTheErrorAndNeverOpensSend() async {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))

        await harness.flow.start(destination: paymentRequestDestination)

        XCTAssertNil(harness.flow.sendViewModel)
        XCTAssertNotEqual(harness.flow.step, .send)
        XCTAssertEqual(harness.finishes.requestFailures, [requestExpired])
        XCTAssertTrue(harness.finishes.all.isEmpty, "a request failure does not end the flow")
    }

    /// A payment-request error is not an exit: the host keeps Address on screen, so an Identity ID entered as the
    /// correction is still looked up and opens Send instead of stopping in Checking.
    func testAddressStaysUsableAfterAPaymentRequestError() async throws {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))
        harness.lookup.results = [.found(foundRecipient)]
        harness.flow.start()
        harness.flow.addressViewModel?.setText("dash:?r=\(requestURL.absoluteString)")
        await harness.flow.addressViewModel?.continueTapped()
        await eventually(!harness.finishes.requestFailures.isEmpty, "the request never failed")
        XCTAssertEqual(harness.finishes.requestFailures, [requestExpired])
        XCTAssertTrue(harness.finishes.all.isEmpty)

        harness.flow.addressViewModel?.setText(identityID)
        await harness.flow.addressViewModel?.continueTapped()

        await eventually(harness.flow.sendViewModel != nil, "the corrected entry never opened Send")
        XCTAssertEqual(harness.flow.sendViewModel?.recipientName, alice)
    }

    /// O37: a required request (`req-r`) is never replaced by the link's own address, from a link or a scan.
    func testAFailedRequiredRequestShowsTheErrorAndNeverPaysTheAddress() async {
        let link = "dash:\(coreAddress)?amount=1&req-r=\(requestURL.absoluteString)"
        for requestCleared in [false, true] {
            let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))
            _ = await scan(harness, link, requestCleared: requestCleared)
            await eventually(!harness.finishes.requestFailures.isEmpty, "requestCleared \(requestCleared)")
            XCTAssertNil(harness.flow.sendViewModel, "requestCleared \(requestCleared)")
            XCTAssertEqual(harness.finishes.requestFailures, [requestExpired], "requestCleared \(requestCleared)")
        }
    }

    func testAFailedFetchWithAValidFallbackAddressSendsToThatAddressUnlocked() async throws {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))

        await harness.flow.start(destination: coreDestination(amountDuffs: oneDash, requestURL: requestURL))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertFalse(send.isAmountLocked, "the request URL is dropped, as in the current Send")
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// The request URL is dropped, the sender of a link another app opened is not: the standard send of the link's
    /// own address finishes with the payack callback.
    func testAFailedFetchOfALinkAnotherAppOpenedFinishesTheFallbackSendWithThePayAck() async throws {
        let standardSend = FakeStandardSend()
        let harness = makeHarness(
            fetchResult: .failure(FakeFetchError(message: "Request expired")),
            executor: ExternalSendExecutor(
                standardSend: standardSend, balances: FakeBalances(values: [.core: 5 * oneDash]),
                prompt: AllowingPrompt(), logOutcome: { _, _ in }, paymentNetwork: { .testnet }))

        await scan(
            harness, "dash:\(coreAddress)?amount=1&r=\(requestURL.absoluteString)&sender=merchantapp",
            openedByApp: true)
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        await confirm.confirm()

        XCTAssertEqual(standardSend.broadcasts, 1)
        XCTAssertEqual(harness.finishes.all, [.success(
            .transactionDetails, txidWire: Data(repeating: 0xe9, count: 32),
            callbackURL: URL(string: "merchantapp://callback=payack&address=\(coreAddress)&txid="
                + String(repeating: "e9", count: 32)))])
    }

    // MARK: - Address to Send

    func testAResolvedAddressOpensSendWithTheIdentityRecipient() async throws {
        let harness = makeHarness()
        harness.lookup.results = [.found(foundRecipient)]

        harness.flow.start()
        harness.flow.addressViewModel?.setText(identityID)
        await harness.flow.addressViewModel?.continueTapped()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertEqual(harness.flow.sendViewModel?.recipientName, alice)
    }

    func testAnInvalidAddressNeverOpensSend() async {
        let harness = makeHarness()

        harness.flow.start()
        harness.flow.addressViewModel?.setText("garbage")
        await harness.flow.addressViewModel?.continueTapped()

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertNil(harness.flow.sendViewModel)
    }

    // MARK: - Send to Confirm and back

    func testSendContinueOpensConfirmForTheEnteredRequest() async throws {
        let harness = makeHarness()

        let confirm = try await openConfirm(harness)

        XCTAssertEqual(harness.flow.step, .confirm)
        XCTAssertEqual(confirm.state, .ready, "Confirm opens with the send already prepared")
        XCTAssertEqual(confirm.fromText, "Core")
        XCTAssertEqual(confirm.amountDuffs, Int64(oneDash))
    }

    /// Continue prepares while Send is on screen with Continue busy, and Confirm opens only afterwards; the PIN
    /// prompt comes on Confirm's Send (ADR-0093).
    func testContinuePreparesWhileSendIsShownAndOpensConfirmWhenPrepared() async throws {
        let harness = makeHarness()
        let send = try await openSend(harness)
        var stepAtPrepare: ExternalSendFlow.Step?
        var continueBusyAtPrepare = false
        var continueEnabledAtPrepare = true
        harness.executor.onPrepare = { [unowned flow = harness.flow] in
            stepAtPrepare = flow.step
            continueBusyAtPrepare = send.isContinueLoading
            continueEnabledAtPrepare = send.isContinueEnabled
        }

        await send.proceed()

        XCTAssertEqual(stepAtPrepare, .send, "the send is prepared before Confirm opens")
        XCTAssertTrue(continueBusyAtPrepare, "Continue shows busy while it prepares")
        XCTAssertFalse(continueEnabledAtPrepare, "a second tap meanwhile starts nothing")
        XCTAssertEqual(harness.flow.step, .confirm)
        let confirm = try XCTUnwrap(harness.flow.confirmViewModel)
        XCTAssertEqual(confirm.state, .ready)
        XCTAssertEqual(confirm.feeText, (226 as UInt64).formattedDashAmount)
        XCTAssertFalse(send.isContinueLoading)
    }

    /// ADR-0093: a cancelled or failed prompt sends nothing and goes back to Send, where Continue prepares again.
    func testARefusedPromptOnConfirmsSendGoesBackToSend() async throws {
        for refusal in [ConfirmAuthorization.promptRefused] {
            let harness = makeHarness()
            harness.executor.authorizeResults = [refusal]
            let send = try await openSend(harness)
            await send.proceed()
            let confirm = try XCTUnwrap(harness.flow.confirmViewModel)
            XCTAssertEqual(harness.executor.authorizations, 0, "Continue asks for no PIN")

            await confirm.confirm()

            XCTAssertEqual(harness.executor.authorizations, 1, "\(refusal)")
            XCTAssertEqual(harness.flow.step, .send, "\(refusal): nothing was sent; back on Send")
            XCTAssertNil(harness.flow.confirmViewModel, "\(refusal)")
            XCTAssertEqual(harness.executor.sends, 0, "\(refusal)")
            XCTAssertTrue(harness.finishes.all.isEmpty, "\(refusal)")

            await confirm.confirm()
            XCTAssertEqual(harness.executor.sends, 0, "\(refusal): the closed Confirm sends nothing")

            await send.proceed()
            let again = try XCTUnwrap(harness.flow.confirmViewModel, "\(refusal): Continue prepares again")
            await again.confirm()

            XCTAssertEqual(harness.executor.authorizations, 2, "\(refusal): the next Send asks again, once")
            XCTAssertEqual(harness.executor.sends, 1, "\(refusal)")
        }
    }

    /// A refusal Confirm's Send found before its prompt ends the send on Send failed, in its own words; nothing is
    /// sent and no prompt was asked.
    func testARefusalBeforeThePromptEndsOnSendFailed() async throws {
        let harness = makeHarness()
        harness.executor.authorizeResults = [.refused(.notSent(.offline))]
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        XCTAssertEqual(harness.executor.authorizations, 1)
        XCTAssertEqual(harness.executor.sends, 0)
    }

    func testCancellingConfirmReturnsToSendKeepingTheAmount() async throws {
        let harness = makeHarness()
        let send = try await openSend(harness)
        await send.proceed()

        harness.flow.confirmViewModel?.cancel()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertIdentical(harness.flow.sendViewModel, send)
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    func testAPreparationThatReportsAPromptReturnsToSendWithoutAnError() async throws {
        let harness = makeHarness()
        harness.executor.prepareResults = [.failure(.authenticationCancelled)]
        let send = try await openSend(harness)

        await send.proceed()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// The executor refuses a Core-funded send during the restore sync even when Send has not yet seen the sync state
    /// change; back on Send, the holder sees the gate and Continue is off.
    func testARestoreSyncRefusalAtContinueShowsTheGateOnSend() async throws {
        let harness = makeHarness()
        harness.executor.prepareResults = [.failure(.initialRestoreSync)]
        let send = try await openSend(harness)
        XCTAssertTrue(send.isContinueEnabled)
        harness.restoreSync.isRunning = true

        await send.proceed()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertTrue(send.isBlockedBySync)
        XCTAssertFalse(send.isContinueEnabled)
    }

    /// Continue's prepare found the source held (a hold that started while Send was open): Confirm closes back onto
    /// Send, which reads the source again and says it is not read, with the amount kept.
    func testASourceHeldAtContinueReadsTheSourceAgainOnSend() async throws {
        let harness = makeHarness()
        harness.executor.prepareResults = [.failure(.sourceHeld)]
        let send = try await openSend(harness, pinned: .shielded)
        XCTAssertTrue(send.isContinueEnabled)
        let reads = harness.balances.reads
        XCTAssertFalse(harness.states.hasPendingEvents, "the events Send opened on were delivered as it subscribed")
        harness.states.startHold(.shielded)

        await send.proceed()
        let deadline = Date().addingTimeInterval(5)
        while send.state != .sourceNotRead, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        // The unreadable event lands after Send found the source held.
        harness.states.deliverEvents()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertGreaterThan(harness.balances.reads, reads, "Send reads the source again")
        XCTAssertEqual(send.state, .sourceNotRead)
        XCTAssertFalse(send.isContinueEnabled)
        XCTAssertEqual(send.amountDuffs, oneDash, "the amount is kept")

        // Read once the hold ends, on its readable event: the amount is not marked refused, as «Balance not enough»
        // would mark it.
        harness.states.endHold(.shielded)
        harness.states.deliverEvents()
        let ready = Date().addingTimeInterval(5)
        while send.state != .ready, Date() < ready { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(send.state, .ready)
        XCTAssertTrue(send.isContinueEnabled)
    }

    /// A prepare that cannot read the fee or the balance stays on Send, which opens its own could-not-calculate
    /// dialog with Try again.
    func testAFeeFailureAtContinueStaysOnSendWithItsRetry() async throws {
        for failure in [ExternalSendError.feeUnavailable, .balanceUnavailable] {
            let harness = makeHarness()
            harness.executor.prepareResults = [.failure(failure)]
            let send = try await openSend(harness)
            var steps: [ExternalSendFlow.Step?] = []
            let watch = harness.flow.$step.sink { steps.append($0) }

            await send.proceed()
            watch.cancel()

            XCTAssertFalse(steps.contains(.confirm), "\(failure): Confirm never opened: \(steps)")
            XCTAssertEqual(harness.flow.step, .send, "\(failure)")
            XCTAssertNil(harness.flow.confirmViewModel, "\(failure)")
            XCTAssertEqual(send.state, .feeFailed, "\(failure)")
            XCTAssertTrue(send.isFeeFailureDialogPresented, "\(failure)")
            XCTAssertFalse(send.isContinueLoading, "\(failure)")

            await send.retryFee()

            XCTAssertEqual(send.state, .ready, "\(failure): Try again on Send estimates anew")
        }
    }

    // MARK: - Leaving Send while the send is prepared

    private final class RequestLog {
        var last: SendAmountRequest?
    }

    /// A Continue whose prepare is held: `proceeding` returns once the prepare does.
    private struct HeldContinue {
        let harness: Harness
        let send: SendAmountViewModel
        let proceeding: Task<Void, Never>
    }

    /// Opens Send for a payment request whose send is built by the real executor over `paymentRequests`, and starts
    /// Continue with the next prepare held. `requests` records what Continue hands to the flow.
    private func continueWithAHeldPaymentRequest(
        _ paymentRequests: FakePaymentRequestSend, requests: RequestLog = RequestLog()
    ) async throws -> HeldContinue {
        let harness = makeHarness(fetchResult: .success(details()),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        let toFlow = send.onContinue
        send.onContinue = { request in
            requests.last = request
            await toFlow?(request)
        }
        paymentRequests.holdsNextPrepare = true
        let proceeding = Task { await send.proceed() }
        await eventually(paymentRequests.isHoldingPrepare, "the prepare never started")
        return HeldContinue(harness: harness, send: send, proceeding: proceeding)
    }

    /// A send prepared after the holder opened Select source is discarded, which gives the request's single-use claim
    /// back, and never opens Confirm; the same request can then be prepared again.
    func testAPreparationFinishingAfterSelectSourceOpenedIsDiscardedAndNeverOpensConfirm() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let held = try await continueWithAHeldPaymentRequest(paymentRequests)
        let (harness, send, proceeding) = (held.harness, held.send, held.proceeding)

        await harness.flow.showSelectSource()
        paymentRequests.resumePrepare()
        await proceeding.value

        XCTAssertEqual(harness.flow.step, .selectSource, "the flow stays where the holder went")
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertEqual(paymentRequests.releases, 1, "the prepared send is discarded once")

        harness.flow.closeSelectSource()
        await send.proceed()

        XCTAssertEqual(harness.flow.step, .confirm, "the request can be prepared again")
        XCTAssertEqual(harness.flow.confirmViewModel?.state, .ready)
        XCTAssertEqual(paymentRequests.prepared.count, 2)
        XCTAssertEqual(paymentRequests.releases, 1)
    }

    /// Picking a source returns to the same Send, so the flow tells a send prepared before the pick by its own
    /// record, not by the screen.
    func testAPreparationFinishingAfterASourcePickIsDiscarded() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let held = try await continueWithAHeldPaymentRequest(paymentRequests)
        let (harness, proceeding) = (held.harness, held.proceeding)

        await harness.flow.showSelectSource()
        harness.flow.closeSelectSource()
        paymentRequests.resumePrepare()
        await proceeding.value

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertNil(harness.flow.confirmViewModel, "Confirm never opens for a send prepared before the change")
        XCTAssertEqual(paymentRequests.releases, 1)
    }

    func testAPreparationFinishingAfterBackFromSendIsDiscarded() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let held = try await continueWithAHeldPaymentRequest(paymentRequests)
        let (harness, proceeding) = (held.harness, held.proceeding)

        harness.flow.backFromSend()
        paymentRequests.resumePrepare()
        await proceeding.value

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertEqual(paymentRequests.releases, 1)
    }

    func testAPreparationFailingAfterBackFromSendShowsNothing() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let held = try await continueWithAHeldPaymentRequest(paymentRequests)
        let (harness, proceeding) = (held.harness, held.proceeding)
        var steps: [ExternalSendFlow.Step?] = []
        let watch = harness.flow.$step.sink { steps.append($0) }
        defer { watch.cancel() }

        harness.flow.backFromSend()
        paymentRequests.resumePrepare(failing: FakeFetchError(message: "offline"))
        await proceeding.value

        XCTAssertEqual(steps.last, .address)
        XCTAssertFalse(steps.dropFirst().contains(.send), "the failure never brings Send back: \(steps)")
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertEqual(paymentRequests.releases, 0, "nothing was prepared, nothing to discard")
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// Of two Continues only the latest opens Confirm, even when the earlier one finishes last, and the send that
    /// finishes is the one Confirm showed.
    func testOnlyTheLatestOfTwoContinuesOpensConfirm() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let requests = RequestLog()
        let held = try await continueWithAHeldPaymentRequest(paymentRequests, requests: requests)
        let (harness, send, proceeding) = (held.harness, held.send, held.proceeding)

        await send.onContinue?(try XCTUnwrap(requests.last))
        let latest = try XCTUnwrap(harness.flow.confirmViewModel)
        paymentRequests.resumePrepare()
        await proceeding.value

        XCTAssertIdentical(harness.flow.confirmViewModel, latest, "the earlier preparation never replaces it")
        XCTAssertEqual(harness.flow.step, .confirm)
        XCTAssertEqual(paymentRequests.releases, 1, "the earlier preparation is discarded")

        await latest.confirm()

        XCTAssertEqual(harness.finishes.all, [.success(
            .transactionDetails, txidWire: FakePaymentRequestSend.txidWire(ofPrepare: 2), callbackURL: nil)])
    }

    func testBalanceNoLongerCoveringTheFeeReturnsToSendAndEstimatesAgain() async throws {
        let harness = makeHarness()
        harness.executor.prepareResults = [.failure(.balanceNotEnough)]
        let send = try await openSend(harness)
        let estimatesBefore = harness.estimator.calls

        await send.proceed()

        XCTAssertEqual(harness.flow.step, .send)
        await eventually(harness.estimator.calls > estimatesBefore, "Send did not call confirmReportedNotEnough")
    }

    /// Preparation found that only coins still confirming would fund the lock: Send says they are still confirming,
    /// never the fee failure.
    func testCoinsStillConfirmingAtContinueReturnToSendWithTheirReason() async throws {
        let harness = makeHarness()
        harness.executor.prepareResults = [.failure(.fundsStillConfirming(confirmingDuffs: 70_000_000,
                                                                          nothingUsableYet: false))]
        let savedMinOutput = ExternalSendFeeEstimator.minOutputCredits
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        defer { ExternalSendFeeEstimator.minOutputCredits = savedMinOutput }
        let send = try await openSend(harness, address: platformAddress)
        XCTAssertEqual(send.route, .coreToPlatform, "the asset-lock route that produces this refusal")

        await send.proceed()

        XCTAssertEqual(harness.flow.step, .send)
        let confirming = SendAmountError.fundsStillConfirming(70_000_000, nothingUsableYet: false).errorDescription
        await eventually(send.amountErrorMessage == confirming, "Send did not say the funds are still confirming")
        XCTAssertNotEqual(send.state, .feeFailed)
    }

    // MARK: - Outcomes (ADR-0040)

    func testSentCoreToCoreFinishesWithTheTransactionScreenAndItsTxid() async throws {
        let harness = makeHarness()
        let display = Data((0 ..< 32).map { UInt8($0) })
        harness.executor.coreTxHash = display
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        XCTAssertEqual(harness.finishes.all,
                       [.success(.transactionDetails, txidWire: Data(display.reversed()), callbackURL: nil)])
    }

    /// A send with no Core transaction shows what its Confirm showed, sent now.
    func testSentFromShieldedOrPlatformShowsTheSendDetailsOfItsConfirm() async throws {
        for source in [SendSource.shielded, .platform] {
            let harness = makeHarness()
            let confirm = try await openConfirm(harness, pinned: source)
            let before = Date()

            await confirm.confirm()

            guard harness.finishes.all.count == 1,
                  case let .success(.sendDetails(details), txidWire, callbackURL)? = harness.finishes.all.first else {
                return XCTFail("\(source): expected the send details, got \(harness.finishes.all)")
            }
            XCTAssertEqual(details, confirm.sentDetails(at: details.date), "\(source)")
            XCTAssertGreaterThanOrEqual(details.date, before, "\(source)")
            XCTAssertEqual(details.fromText, confirm.fromText, "\(source)")
            XCTAssertEqual(details.feeText, confirm.feeText, "\(source)")
            XCTAssertNotNil(details.feeText, "\(source)")
            XCTAssertNil(txidWire)
            XCTAssertNil(callbackURL)
            XCTAssertEqual(harness.flow.step, .sent(.sendDetails(details)))
            XCTAssertNil(harness.flow.confirmViewModel)
        }
    }

    /// A Core send with no transaction screen to open (a routed Core → Shielded / Identity plan has no txid) shows
    /// what its Confirm showed, as every other send without one.
    func testSentFromCoreWithoutATxidShowsTheSendDetailsOfItsConfirm() async throws {
        let harness = makeHarness()
        harness.executor.coreHasTxid = false
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        guard harness.finishes.all.count == 1,
              case let .success(.sendDetails(details), nil, nil)? = harness.finishes.all.first else {
            return XCTFail("expected the send details, got \(harness.finishes.all)")
        }
        XCTAssertEqual(details, confirm.sentDetails(at: details.date))
    }

    func testInFlightShowsTheToastAndClosesTheFlow() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .inFlight
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        XCTAssertEqual(harness.finishes.all, [.toast(
            title: "Send in progress",
            message: "Don't send it again. It can take a few minutes to finish.")])
    }

    func testLockHeldOpensTheLockHeldSheetAndKeepsTheFlowOpen() async throws {
        let lock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x0C, count: 32), vout: 0)
        let harness = makeHarness()
        harness.executor.sendOutcome = .lockHeld(lock)
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        XCTAssertEqual(harness.flow.step, .lockHeld)
        XCTAssertEqual(harness.flow.lockHeldViewModel?.lock, lock)
        XCTAssertTrue(harness.finishes.all.isEmpty, "the flow stays open for Finish or Close")
    }

    /// The held lock finishes the send Confirm showed: the success screen shows it, sent when Finish ended.
    func testFinishOnALockHeldSendResumesTheLockAndShowsTheSendDetailsOfItsConfirm() async throws {
        let lock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x0D, count: 32), vout: 3)
        let resumer = FakeLockResumer()
        let harness = makeHarness(lockResumer: resumer)
        harness.executor.sendOutcome = .lockHeld(lock)
        let confirm = try await openConfirm(harness)
        await confirm.confirm()

        let beforeFinish = Date()
        await harness.flow.lockHeldViewModel?.finish()

        XCTAssertEqual(resumer.resumed, [lock])
        guard harness.finishes.all.count == 1,
              case let .success(.sendDetails(details), nil, nil)? = harness.finishes.all.first else {
            return XCTFail("expected the send details, got \(harness.finishes.all)")
        }
        XCTAssertEqual(details, confirm.sentDetails(at: details.date))
        XCTAssertGreaterThanOrEqual(details.date, beforeFinish, "dated when Finish ended, not when Confirm sent")
        XCTAssertEqual(harness.flow.step, .sent(.sendDetails(details)))
    }

    /// Every way the held-lock sheet ends without a Finish result is one exit, `leftHeldLock`: the sheet's Close (and
    /// SwiftUI writing it closed as the host is dismissed) and `close()` from the host.
    func testEveryWayTheHeldLockSheetEndsIsOneExit() async throws {
        for end in ["closeFromLockHeld", "close"] {
            let resumer = FakeLockResumer()
            let harness = makeHarness(lockResumer: resumer)
            harness.executor.sendOutcome = .lockHeld(
                HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x0E, count: 32), vout: 0))
            let confirm = try await openConfirm(harness)
            await confirm.confirm()

            if end == "close" { harness.flow.close() } else { harness.flow.closeFromLockHeld() }

            XCTAssertTrue(resumer.resumed.isEmpty, end)
            XCTAssertEqual(harness.finishes.all, [.leftHeldLock(finishing: false)], end)
        }
    }

    /// Holds the flow as its host does while the sheet is up; `leave()` closes the sheet and lets the flow go, as the
    /// host's dismissal does, so the late path is proven with the flow gone.
    private final class HeldFlow {
        var flow: ExternalSendFlow?
        weak var weakFlow: ExternalSendFlow?
        init(_ flow: ExternalSendFlow) {
            self.flow = flow
            weakFlow = flow
        }
        @MainActor func leave() {
            flow?.closeFromLockHeld()
            flow = nil
        }
    }

    private func heldLockFlow(
        _ resumer: FakeLockResumer, late: @escaping (ExternalSendFlow.Finish, UInt64) -> Void
    ) async throws -> (lockHeld: SendLockHeldViewModel, held: HeldFlow, finishes: FinishLog) {
        var harness: Harness? = makeHarness(lockResumer: resumer)
        let flow = try XCTUnwrap(harness?.flow)
        flow.onLateFinish = late
        harness?.executor.sendOutcome = .lockHeld(
            HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x0F, count: 32), vout: 0))
        let confirm = try await openConfirm(try XCTUnwrap(harness))
        await confirm.confirm()
        let lockHeld = try XCTUnwrap(flow.lockHeldViewModel)
        let finishes = try XCTUnwrap(harness?.finishes)
        harness = nil
        return (lockHeld, HeldFlow(flow), finishes)
    }

    /// The resume can wait for a proof without a deadline, so Close stays available while Finish runs. Leaving ends
    /// the flow as `leftHeldLock(finishing: true)` ("in progress"); the resume is not cancelled and blocks no other
    /// payment, and its result is reported once after the flow and its host are gone.
    func testAFinishLeftWhileRunningReportsItsResultAfterTheFlowIsGone() async throws {
        let resumer = FakeLockResumer()
        var late: [(ExternalSendFlow.Finish, UInt64)] = []
        let setup = try await heldLockFlow(resumer) { late.append(($0, $1)) }
        var cancelledAfterClose: Bool?
        resumer.onResume = {
            XCTAssertFalse(ExternalSendFlow.isAnySendRunning, "a Finish blocks only its own lock")
            setup.held.leave()
            cancelledAfterClose = Task.isCancelled
        }

        await setup.lockHeld.finish()

        XCTAssertFalse(try XCTUnwrap(cancelledAfterClose), "leaving does not cancel the resume")
        XCTAssertEqual(setup.finishes.all, [.leftHeldLock(finishing: true)])
        XCTAssertNil(setup.held.weakFlow, "the flow is gone; the late result does not need it")
        XCTAssertEqual(late.map(\.0), [.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil)])
    }

    /// A Finish that fails, or whose authentication is cancelled, after the holder left says where to finish the lock:
    /// the money is still in it, and "in progress" is not the last word.
    func testAFinishThatEndsWithoutPayingAfterTheHolderLeftSaysWhereToFinishIt() async throws {
        let endings: [Error] = [AssetLockRecoveryService.RecoveryError.failed("x"),
                                DWIdentityAuthorizer.AuthError.cancelled,
                                AssetLockRecoveryService.RecoveryError.inProgress("busy")]
        for ending in endings {
            let resumer = FakeLockResumer()
            resumer.failure = ending
            var late: [ExternalSendFlow.Finish] = []
            let setup = try await heldLockFlow(resumer) { finish, _ in late.append(finish) }
            resumer.onResume = { setup.held.leave() }

            await setup.lockHeld.finish()

            XCTAssertEqual(late, [SendLockHeldViewModel.leftFinish], "\(ending)")
        }
    }

    /// The host's side of a held lock: replaces `DetachedSendOutcomes`' seams so what it shows, and when, is recorded.
    private func recordDetachedOutcomes(canShow: @escaping () -> Bool, over presenter: @escaping () -> UIViewController?)
        -> () -> [String?] {
        let saved = (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter,
                     DetachedSendOutcomes.currentWalletGeneration, DetachedSendOutcomes.show)
        var shown: [String?] = []
        DetachedSendOutcomes.resetForTests()
        DetachedSendOutcomes.canShow = canShow
        DetachedSendOutcomes.presenter = presenter
        DetachedSendOutcomes.currentWalletGeneration = { SwiftDashSDKWalletRuntime.activeWalletGeneration }
        DetachedSendOutcomes.show = { notice, _ in shown.append(notice.text) }
        addTeardownBlock { @MainActor in
            DetachedSendOutcomes.resetForTests()
            (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter,
             DetachedSendOutcomes.currentWalletGeneration, DetachedSendOutcomes.show) = saved
        }
        return { shown }
    }

    /// A host showing a held-lock sheet, in a visible window.
    private func hostOnAHeldLock(_ resumer: FakeLockResumer) async throws -> (Harness, UIViewController) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        let harness = makeHarness(lockResumer: resumer)
        harness.executor.sendOutcome = .lockHeld(
            HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0x1F, count: 32), vout: 0))
        let host = ExternalSendHostController(flow: harness.flow)
        root.present(host, animated: false)
        await eventually(host.view.window != nil && !host.isBeingPresented, "the host was never presented")
        let confirm = try await openConfirm(harness)
        await confirm.confirm()
        XCTAssertEqual(harness.flow.step, .lockHeld)
        return (harness, root)
    }

    private var leftFinishText: String {
        "Transfer not finished. Your Dash is held for this transfer. Finish it from the transaction details."
    }

    /// The held lock's notice shows once, after the screens it would otherwise sit on are gone.
    func testTheHeldLockNoticeShowsOnceAfterTheScreensAreGone() async throws {
        let (harness, root) = try await hostOnAHeldLock(FakeLockResumer())
        let shown = recordDetachedOutcomes(canShow: { true }, over: { root })

        harness.flow.closeFromLockHeld()

        await eventually(root.presentedViewController == nil && shown().count == 1, "the notice never showed")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(shown().count, 1, "posted once, whichever of the dismissal and viewDidDisappear came first")
        XCTAssertEqual(shown().first, leftFinishText)
    }

    /// A Finish left while it runs: "in progress" is superseded by its result, which alone shows.
    func testTheInProgressNoticeIsSupersededByTheFinishResult() async throws {
        let resumer = FakeLockResumer()
        let (harness, root) = try await hostOnAHeldLock(resumer)
        var unlocked = false
        let shown = recordDetachedOutcomes(canShow: { unlocked }, over: { root })
        let lockHeld = try XCTUnwrap(harness.flow.lockHeldViewModel)
        resumer.onResume = { [flow = harness.flow] in flow.closeFromLockHeld() }

        await lockHeld.finish()
        await eventually(root.presentedViewController == nil, "the host never left")
        try await Task.sleep(nanoseconds: 100_000_000)
        unlocked = true
        DetachedSendOutcomes.deliver()

        XCTAssertEqual(shown(), ["Sent"], "the result alone shows; the in-progress notice was superseded")
    }

    func testNotSentOpensSendFailedWithTheReason() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.offline)
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        guard case .sendFailed(let content) = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        XCTAssertEqual(content.reason, NotSentReason.offline.localizedMessage)
        XCTAssertEqual(content.info, "Nothing was sent. Your money is still in your Core balance.")
        XCTAssertTrue(harness.finishes.all.isEmpty, "the flow stays open for Retry or Close")
    }

    // MARK: - The host left while the send ran

    /// A link, a scan or DashConnect dismissed the host mid-send: the failure is still reported, as the flow's finish,
    /// rather than waiting on a Send failed sheet that is gone.
    func testASendThatFailsAfterItsHostLeftIsReportedAsAFinish() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.offline)
        let confirm = try await openConfirm(harness)
        var wasSending = false
        harness.executor.onSend = { [flow = harness.flow] in
            wasSending = flow.isSending
            flow.detach()
        }

        await confirm.confirm()

        XCTAssertTrue(wasSending)
        guard case .failedAfterLeaving(let content) = harness.finishes.all.first else {
            return XCTFail("expected failedAfterLeaving, got \(harness.finishes.all)")
        }
        XCTAssertEqual(harness.finishes.all.count, 1)
        XCTAssertEqual(content.reason, NotSentReason.offline.localizedMessage)
        XCTAssertNotEqual(harness.flow.step, .sendFailed(content), "no sheet opens for a host that is gone")
    }

    #if DASHPAY
    /// Every outcome of a detached flow ends it, with what it means: a contact payment whose plan no longer held at
    /// the send (`.notSent(.balanceChanged)`, which Confirm turns into a return to Send) has no Send to go back to once
    /// its host left, so it ends the flow once, as not sent, and the host that holds the flow hears it.
    func testAContactPaymentsPlanChangeAfterItsHostLeftEndsTheFlowAsNotSent() async throws {
        let harness = makeHarness()
        harness.executor.holdsSend = true
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let contact = ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))
        await harness.flow.start(destination: Destination(contact: try XCTUnwrap(ContactTarget(contact: contact))))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        XCTAssertEqual(send.route, .shieldedToContact)
        await send.setAmountText("0.01")
        await send.proceed()
        let confirm = try XCTUnwrap(harness.flow.confirmViewModel)
        let sending = Task { await confirm.confirm() }
        for _ in 0 ..< 200 where !harness.executor.isHoldingSend { await Task.yield() }
        XCTAssertTrue(harness.flow.isSending)
        harness.flow.detach()

        harness.executor.releaseSend()
        await sending.value

        guard case .failedAfterLeaving(let content) = harness.finishes.all.first else {
            return XCTFail("expected failedAfterLeaving, got \(harness.finishes.all)")
        }
        XCTAssertEqual(harness.finishes.all.count, 1, "the flow ended once, with no success")
        XCTAssertEqual(content.reason, NotSentReason.failed.localizedMessage)
    }
    #endif

    /// A contact payment starts only while its Confirm is on screen: while Confirm's Send asks for the PIN nothing is
    /// sending, so the host's dismissal (a link, a scan, DashConnect) ends the flow closed and voids the check, and a
    /// PIN given afterwards sends nothing. With Confirm still on screen a given check sends as before.
    func testADismissalWhileConfirmsCheckIsAskedSendsNothing() async throws {
        for dismissed in [true, false] {
            let harness = makeHarness()
            harness.executor.holdsAuthorize = true
            let confirm = try await openConfirm(harness)
            let confirming = Task { await confirm.confirm() }
            for _ in 0 ..< 200 where !harness.executor.isHoldingAuthorize { await Task.yield() }
            XCTAssertEqual(confirm.state, .authorizing)
            XCTAssertFalse(harness.flow.isSending, "nothing is sending while the check is asked")
            XCTAssertFalse(confirm.isDismissLocked)
            XCTAssertFalse(confirm.isConfirmEnabled, "no second tap while the check is asked")
            if dismissed {
                // What the host does when it leaves with no send running (`viewDidDisappear`).
                harness.flow.detach()
                harness.flow.close()
            }

            harness.executor.releaseAuthorize()
            await confirming.value

            XCTAssertEqual(harness.executor.sendCount, dismissed ? 0 : 1, "dismissed=\(dismissed)")
            if dismissed {
                XCTAssertEqual(harness.finishes.all, [.closed])
            } else {
                guard case .success = harness.finishes.all.first else {
                    return XCTFail("expected success, got \(harness.finishes.all)")
                }
            }
        }
    }

    /// A lock held while the host was gone: no sheet opens for it; a Toast says to finish it from the transaction
    /// details.
    func testALockHeldAfterItsHostLeftIsReportedAsAToast() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .lockHeld(
            HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0xAB, count: 32), vout: 1))
        let confirm = try await openConfirm(harness)
        harness.executor.onSend = { [flow = harness.flow] in flow.detach() }

        await confirm.confirm()

        XCTAssertEqual(harness.finishes.all, [.leftHeldLock(finishing: false)])
        XCTAssertNotEqual(harness.flow.step, .lockHeld, "no sheet opens for a host that is gone")
        XCTAssertNil(harness.flow.lockHeldViewModel)
    }

    /// The money moved while the host was gone: the success is reported, with the merchant's callback data.
    func testASendThatSucceedsAfterItsHostLeftStillReportsTheSuccess() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        harness.executor.onSend = { [flow = harness.flow] in flow.detach() }

        await confirm.confirm()

        guard case .success = harness.finishes.all.first else {
            return XCTFail("expected success, got \(harness.finishes.all)")
        }
        XCTAssertEqual(harness.finishes.all.count, 1)
    }

    /// A Max not confirmed at send shows Send failed with why, and Send is read again behind it, so Retry opens it
    /// on the balance as it is now.
    func testAMaxNotConfirmedAtSendShowsWhyAndReadsSendAgainBehindIt() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let confirm = try await openConfirm(harness)
        let send = try XCTUnwrap(harness.flow.sendViewModel)

        await confirm.confirm()

        guard case .sendFailed(let content)? = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        XCTAssertEqual(content.reason, NotSentReason.balanceChanged.localizedMessage)
        for _ in 0 ..< 200 where send.state != .notEnough { await Task.yield() }
        XCTAssertEqual(send.state, .notEnough, "Send read the balance again for the refused amount")

        harness.flow.retryFromSendFailed()
        guard case .send? = harness.flow.step else {
            return XCTFail("expected send, got \(String(describing: harness.flow.step))")
        }
    }

    /// Closing Send failed while the Max is planned again behind it closes Send too: nothing goes on asking.
    func testClosingSendFailedClosesSendBehindIt() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let confirm = try await openConfirm(harness)
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await confirm.confirm()

        harness.flow.closeFromSendFailed()
        XCTAssertTrue(send.isClosed, "the flow ended, and Send with it")
    }

    /// Going back from Send to Address closes that Send: its reads and plans stop with it.
    func testGoingBackFromSendClosesIt() async throws {
        let harness = makeHarness()
        let send = try await openSend(harness)
        harness.flow.backFromSend()
        XCTAssertTrue(send.isClosed)
        guard case .address? = harness.flow.step else {
            return XCTFail("expected address, got \(String(describing: harness.flow.step))")
        }
    }

    /// Going back to Address while Confirm shows drops that Confirm: its late return to Send moves no step.
    func testAConfirmLeftByGoingBackReportsNothing() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        harness.flow.backFromSend()
        XCTAssertTrue(confirm.isClosed, "the prepared send is discarded")
        confirm.onBackToSend?(.feeFailed)
        guard case .address? = harness.flow.step else {
            return XCTFail("expected address, got \(String(describing: harness.flow.step))")
        }
    }

    /// Back does nothing while a send runs: Send and its Confirm stay, so the send's outcome still shows.
    func testBackIsRefusedWhileASendRuns() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        harness.executor.holdsSend = true
        let sending = Task { await confirm.confirm() }
        for _ in 0 ..< 200 where !harness.executor.isHoldingSend { await Task.yield() }

        harness.flow.backFromSend()
        XCTAssertNotNil(harness.flow.sendViewModel)
        XCTAssertTrue(harness.flow.isSending)
        if case .confirm? = harness.flow.step {} else {
            XCTFail("expected confirm, got \(String(describing: harness.flow.step))")
        }

        harness.executor.releaseSend()
        await sending.value
        XCTAssertFalse(harness.finishes.all.isEmpty, "the send's outcome reached the flow")
    }

    /// A Max not confirmed at send after its host left ends as not sent, with the same text.
    func testAMaxRefusedAfterItsHostLeftEndsAsNotSent() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let confirm = try await openConfirm(harness)
        harness.executor.onSend = { [flow = harness.flow] in flow.detach() }

        await confirm.confirm()

        guard case .failedAfterLeaving = harness.finishes.all.first else {
            return XCTFail("expected failedAfterLeaving, got \(harness.finishes.all)")
        }
        XCTAssertEqual(harness.finishes.all.count, 1)
    }

    /// While a send runs, in any flow, no new scan or link opens: the same request could be paid again.
    func testASendRunningInAnyFlowRefusesANewScanOrLink() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        var runningDuringSend = false
        harness.executor.onSend = { runningDuringSend = ExternalSendFlow.isAnySendRunning }
        XCTAssertFalse(ExternalSendFlow.isAnySendRunning)

        await confirm.confirm()

        XCTAssertTrue(runningDuringSend)
        XCTAssertFalse(ExternalSendFlow.isAnySendRunning, "over once the send reported")
    }

    /// Close while the send waits on the network says it is in progress; how the send then ends still reaches the
    /// holder once, as a notice for the wallet it was sent from, even after the flow ended.
    func testASendClosedWhileWaitingReportsHowItEndedOnce() async throws {
        let harness = makeHarness()
        var late: [(ExternalSendFlow.Finish, UInt64)] = []
        harness.flow.onLateFinish = { late.append(($0, $1)) }
        let confirm = try await openConfirm(harness)
        harness.executor.reportsSlowNetwork = true
        harness.executor.holdsSend = true
        harness.executor.sendOutcome = .notSent(.offline)
        let sending = Task { await confirm.confirm() }
        addTeardownBlock { @MainActor in
            harness.executor.releaseSend()
            await sending.value
        }
        for _ in 0 ..< 200 where !harness.executor.isHoldingSend { await Task.yield() }
        confirm.closeWhileWaitingForNetwork()
        guard case .toast? = harness.finishes.all.last else {
            return XCTFail("expected the in-progress Toast, got \(harness.finishes.all)")
        }
        XCTAssertTrue(late.isEmpty)

        harness.executor.releaseSend()
        await sending.value
        XCTAssertEqual(late.count, 1)
        guard case .failedAfterLeaving(let content)? = late.first?.0 else {
            return XCTFail("expected the failure, got \(late.map(\.0))")
        }
        XCTAssertEqual(content.reason, NotSentReason.offline.localizedMessage)
        XCTAssertEqual(harness.finishes.all.count, 1, "the ended flow moves no step")
    }

    /// A send closed while waiting that then went through reports it was sent, under the wallet it was prepared in;
    /// one still in flight reports nothing new.
    func testASendClosedWhileWaitingReportsSentAndNothingWhileStillInFlight() async throws {
        for (outcome, reports) in [(SendOutcome.sent, true), (.inFlight, false)] {
            let harness = makeHarness()
            var late: [(ExternalSendFlow.Finish, UInt64)] = []
            harness.flow.onLateFinish = { late.append(($0, $1)) }
            let confirm = try await openConfirm(harness)
            harness.executor.reportsSlowNetwork = true
            harness.executor.holdsSend = true
            harness.executor.sendOutcome = outcome
            let sending = Task { await confirm.confirm() }
            for _ in 0 ..< 200 where !harness.executor.isHoldingSend { await Task.yield() }
            confirm.closeWhileWaitingForNetwork()
            harness.executor.releaseSend()
            await sending.value
            guard reports else {
                XCTAssertTrue(late.isEmpty, "still in flight says nothing new")
                continue
            }
            XCTAssertEqual(late.count, 1)
            guard case .success? = late.first?.0 else { return XCTFail("expected Sent, got \(late.map(\.0))") }
            XCTAssertEqual(late.first?.1,
                           harness.flow.sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration)
        }
    }

    /// The host hands a late outcome to the queue that shows it once the unlocked app of that wallet is on screen.
    func testTheHostQueuesALateOutcome() {
        let savedCanShow = DetachedSendOutcomes.canShow
        DetachedSendOutcomes.resetForTests()
        DetachedSendOutcomes.canShow = { false }
        defer {
            DetachedSendOutcomes.canShow = savedCanShow
            DetachedSendOutcomes.resetForTests()
        }
        let flow = makeHarness().flow
        let host = ExternalSendHostController(flow: flow)
        let content = SendFailedContent(title: "Send failed", reason: "You are offline.", info: "Nothing was sent.")
        XCTAssertFalse(host.isProgressNoticeSuperseded)
        flow.onLateFinish?(.failedAfterLeaving(content), 7)
        XCTAssertEqual(DetachedSendOutcomes.pending.map(\.walletGeneration), [7])
        XCTAssertTrue(host.isProgressNoticeSuperseded,
                      "an in-progress Toast still waiting for the dismissal does not show after the outcome")
        withExtendedLifetime(host) {}
    }

    /// A refused scanner has read no payment yet, so it does not speak of "this payment".
    func testTheRefusalWordsThePaymentOnlyWhenThereIsOne() {
        XCTAssertEqual(ExternalSendHostController.refusalText(startsAPayment: true),
                       "Another payment is in progress. This payment was not started. Try again once the other one finishes.")
        XCTAssertEqual(ExternalSendHostController.refusalText(startsAPayment: false),
                       "Another payment is in progress. Try again once it finishes.")
    }

    /// Another flow, opened from the menu or a paste, cannot pay while a send runs: its Continue says this payment
    /// was not started (not that it is in progress) and opens no Confirm.
    func testContinueInAnotherFlowIsRefusedWhileASendRuns() async throws {
        let first = makeHarness()
        let confirm = try await openConfirm(first)
        first.executor.holdsSend = true
        let sending = Task { await confirm.confirm() }
        // Released and awaited on every path: a send left running would refuse every later test's Continue.
        addTeardownBlock { @MainActor in
            first.executor.releaseSend()
            await sending.value
        }
        for _ in 0 ..< 200 where !first.executor.isHoldingSend { await Task.yield() }
        XCTAssertTrue(first.executor.isHoldingSend)

        let second = makeHarness()
        let send = try await openSend(second)
        await send.proceed()
        XCTAssertNil(second.flow.confirmViewModel)
        XCTAssertEqual(second.finishes.requestFailures.map(\.title), ["Another payment is in progress"])
        XCTAssertEqual(second.finishes.requestFailures.map(\.message),
                       ["This payment was not started. Try again once the other one finishes."])

        // A link or the Home scan is refused before it closes the running send's screen.
        let tabBar = UIViewController()
        XCTAssertTrue(ExternalSendHostController.refusedWhileASendRuns(over: tabBar))
        // The Pay screens' readers (Home, Payments) open neither the scanner nor NFC while the send runs.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let pay = DWBasePayViewController()
        let payModel = FakePayModel()
        pay.payModel = payModel
        window.rootViewController = pay
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        pay.performScanQRCodeAction()
        XCTAssertNil(pay.presentedViewController, "no scanner opens while a send runs")
        pay.performNFCReadingAction()
        XCTAssertEqual(payModel.nfcReads, 0, "no NFC read starts while a send runs")
        // The lock screen (`defersPaymentRequests`) shows nothing about a send: no reader is refused there.
        let locked = HeldForUnlockPay()
        let lockedModel = FakePayModel()
        locked.payModel = lockedModel
        locked.performNFCReadingAction()
        XCTAssertEqual(lockedModel.nfcReads, 1)
        // A routed entry dismisses nothing: the running send keeps its screen.
        let routed = EntryScreen()
        let scanned = DWPaymentInputBuilder().paymentInput(with: coreLink)
        for entry in [ExternalSendEntry.link(coreLink), .scanned(scanned), .scanner] {
            ExternalSendLauncher.route(entry, on: routed, isLocked: { false }, holdForUnlock: {})
        }
        XCTAssertEqual(routed.clears, 0)
        XCTAssertFalse(ExternalSendLauncher.isRoutePending)
        // The Address field's scanner too.
        let host = ExternalSendHostController(flow: second.flow)
        pay.present(host, animated: false)
        await eventually(host.view.window != nil && !host.isBeingPresented, "the host was never presented")
        host.presentScanner()
        XCTAssertNil(host.presentedViewController, "the Address field's scanner does not open while a send runs")

        first.executor.releaseSend()
        await sending.value
        XCTAssertFalse(ExternalSendFlow.isAnySendRunning)
        XCTAssertFalse(ExternalSendHostController.refusedWhileASendRuns(over: tabBar))
        withExtendedLifetime(second) {}
    }

    // MARK: - Routing an entry that replaces the screen

    /// The tab bar's part in routing: the same `ModalClearer`, Home and its scanner counted.
    private final class EntryScreen: UIViewController, ExternalSendEntryScreen {
        private lazy var clearer = ModalClearer(self)
        private(set) var clears = 0
        private(set) var homeShown = 0
        private(set) var scannersOpened = 0
        func clearModals(then continuation: @escaping () -> Void) {
            clears += 1
            clearer.clear(then: continuation)
        }
        func showHomeForEntry() { homeShown += 1 }
        func openScanner() { scannersOpened += 1 }
    }

    /// An `EntryScreen` as the root of a visible window, and the flows a route opens built on `harness`'s fakes.
    private func entryScreen(_ harness: Harness) throws -> EntryScreen {
        routeOnTestnet()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let screen = EntryScreen()
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let makeFlow = ExternalSendHostController.makeFlow
        ExternalSendHostController.makeFlow = { harness.flow }
        addTeardownBlock { @MainActor in
            ExternalSendHostController.makeFlow = makeFlow
            // An open still running would hold the next test's scan.
            await self.eventually(!ExternalSendHostController.isAnotherEntryOpening, "an open never finished")
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        return screen
    }

    /// A sheet as the Payments screen is: a navigation controller with a screen pushed on it.
    private func presentSheet(on screen: UIViewController, animated: Bool = true) async -> UINavigationController {
        let sheet = UINavigationController(rootViewController: UIViewController())
        sheet.pushViewController(UIViewController(), animated: false)
        screen.present(sheet, animated: animated)
        if animated {
            await eventually(sheet.view.window != nil && !sheet.isBeingPresented && screen.transitionCoordinator == nil,
                             "the sheet was never presented")
        }
        return sheet
    }

    private func route(_ entry: ExternalSendEntry, on screen: EntryScreen, isLocked: @escaping () -> Bool = { false },
                       hold: @escaping () -> Void = {}) {
        ExternalSendLauncher.route(entry, on: screen, isLocked: isLocked, holdForUnlock: hold)
    }

    private var coreLink: URL { URL(string: "dash:\(coreAddress)")! }

    /// The router reads an entry for the app's network (`WalletEnvironment.networkKind`, mainnet on a host with no
    /// saved network) and the flow it opens is the harness's testnet one: the host is put on testnet until the test
    /// ends, so both read one network, as they do in the app.
    private func routeOnTestnet() {
        addTeardownBlock(putHost(on: .testnet))
    }

    /// A link over a sheet in a navigation controller opens Send once the sheet is gone, on Home.
    func testALinkOverANavigationSheetOpensSendOnceTheSheetIsGone() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        let sheet = await presentSheet(on: screen)

        route(.link(coreLink), on: screen)

        await eventually(screen.presentedViewController is ExternalSendHostController, "Send never opened")
        XCTAssertNil(sheet.presentingViewController, "the sheet is gone")
        XCTAssertEqual(screen.homeShown, 1)
        await eventually(harness.flow.sendViewModel != nil, "the link never opened Send")
    }

    /// A link while a sheet still animates in waits for it, clears it and opens Send.
    func testALinkWhileASheetAnimatesInOpensSendAfterIt() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        let sheet = UINavigationController(rootViewController: UIViewController())
        screen.present(sheet, animated: true)

        route(.link(coreLink), on: screen)

        await eventually(screen.presentedViewController is ExternalSendHostController, "Send never opened")
        XCTAssertNil(sheet.presentingViewController)
    }

    /// A link while a sheet closes itself (animated) waits for that, then opens Send.
    func testALinkWhileASheetClosesItselfOpensSendAfterIt() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        let sheet = await presentSheet(on: screen)
        sheet.dismiss(animated: true)

        route(.link(coreLink), on: screen)

        await eventually(screen.presentedViewController is ExternalSendHostController, "Send never opened")
        XCTAssertNil(sheet.presentingViewController)
    }

    /// With nothing presented the entry opens at once.
    func testALinkWithNothingPresentedOpensSendAtOnce() throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)

        route(.link(coreLink), on: screen)

        XCTAssertTrue(screen.presentedViewController is ExternalSendHostController)
        XCTAssertEqual(screen.clears, 1)
    }

    /// A second entry while the first waits for the modals to clear replaces it: only the latest opens.
    func testOnlyTheLatestOfTwoRoutedEntriesOpens() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)
        var flowsBuilt = 0
        ExternalSendHostController.makeFlow = {
            flowsBuilt += 1
            return harness.flow
        }

        route(.link(coreLink), on: screen)
        route(.link(URL(string: "dash:not-an-address")!), on: screen)

        await eventually(screen.presentedViewController is UIAlertController, "the latest entry never opened")
        XCTAssertEqual(flowsBuilt, 0, "the replaced link opened nothing")
        XCTAssertEqual(screen.homeShown, 1)
    }

    /// The app locked while the modals cleared: the entry is held for the unlock and nothing opens.
    func testAnEntryRoutedWhileTheAppLockedIsHeldForTheUnlock() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)
        var held = 0

        route(.link(coreLink), on: screen, isLocked: { true }, hold: { held += 1 })

        await eventually(held == 1, "the entry was never held")
        XCTAssertNil(screen.presentedViewController, "the modals were cleared, nothing opened")
        XCTAssertEqual(screen.homeShown, 0)
    }

    /// `dashwallet://scanqr` opens Home's scanner once the modals are gone.
    func testScanqrOpensHomesScannerOnceTheModalsAreGone() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)

        route(.scanner, on: screen)

        await eventually(screen.scannersOpened == 1, "the scanner never opened")
        XCTAssertNil(screen.presentedViewController)
        XCTAssertEqual(screen.homeShown, 1)
    }

    /// A code a screen's own scanner reads while an entry is routed opens nothing: the routed one replaces that screen.
    func testAScanReadOnAScreenWhileAnEntryIsRoutedOpensNothing() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        let sheet = await presentSheet(on: screen)
        let landing = try XCTUnwrap(sheet.topViewController)

        route(.link(coreLink), on: screen)
        ExternalSendHostController.present(scanInput("dash:\(coreAddress)"), from: landing)

        XCTAssertNil(landing.presentedViewController)
        await eventually(screen.presentedViewController is ExternalSendHostController, "the routed link never opened")
    }

    /// A code the scanner reads while an earlier scan still opens is dropped.
    func testAScanWhileAnotherStillOpensIsDropped() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.fetcher.holds = true
        let screen = try entryScreen(harness)
        addTeardownBlock { @MainActor in harness.fetcher.release() }
        ExternalSendHostController.present(scanInput("dash:?r=\(requestURL.absoluteString)"), from: screen)
        let host = try XCTUnwrap(screen.presentedViewController as? ExternalSendHostController)
        await eventually(harness.fetcher.isHolding, "the request was never fetched")
        await eventually(host.view.window != nil && !host.isBeingPresented, "the host was never presented")

        ExternalSendHostController.present(scanInput("dash:\(coreAddress)"), from: host)

        XCTAssertNil(host.presentedViewController, "the second scan opened nothing")
    }

    /// A send's outcome that waited for the unlock shows once a routed entry opened, over it, not under it.
    func testAnOutcomeWaitingForTheUnlockShowsOverTheRoutedEntry() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)
        let saved = (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter,
                     DetachedSendOutcomes.currentWalletGeneration, DetachedSendOutcomes.show)
        var shownOver: [UIViewController] = []
        DetachedSendOutcomes.resetForTests()
        DetachedSendOutcomes.canShow = { true }
        DetachedSendOutcomes.presenter = { ExternalSendHostController.toastPresenter(from: screen) }
        DetachedSendOutcomes.currentWalletGeneration = { 7 }
        DetachedSendOutcomes.show = { _, presenter in shownOver.append(presenter) }
        addTeardownBlock { @MainActor in
            DetachedSendOutcomes.resetForTests()
            (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter,
             DetachedSendOutcomes.currentWalletGeneration, DetachedSendOutcomes.show) = saved
        }

        route(.link(coreLink), on: screen)
        DetachedSendOutcomes.post(.init(style: .error, text: "Send failed", callbackURL: nil, walletGeneration: 7))

        XCTAssertTrue(shownOver.isEmpty, "not shown while the modals clear")
        await eventually(shownOver.count == 1, "the outcome never showed")
        XCTAssertTrue(shownOver.first is ExternalSendHostController, "shown over the entry that opened")
    }

    /// A wipe or a network switch drops an entry still waiting for the modals to clear: nothing opens after it.
    func testAnEntryWaitingToOpenIsDroppedByAWipe() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)

        route(.link(coreLink), on: screen)
        ExternalSendLauncher.cancelPendingRoute()

        XCTAssertFalse(ExternalSendLauncher.isRoutePending)
        await eventually(screen.presentedViewController == nil, "the sheet was never cleared")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(screen.presentedViewController, "nothing opened after the wipe")
        XCTAssertEqual(screen.homeShown, 0)
    }

    /// With no wallet on screen (setup, a key migration) the tab bar is out of the window: a link opens nothing on it.
    func testALinkWhileTheTabBarIsNotOnScreenOpensNothing() {
        routeOnTestnet()
        let harness = makeHarness()
        var flowsBuilt = 0
        let makeFlow = ExternalSendHostController.makeFlow
        ExternalSendHostController.makeFlow = {
            flowsBuilt += 1
            return harness.flow
        }
        defer { ExternalSendHostController.makeFlow = makeFlow }
        let screen = EntryScreen()

        route(.link(coreLink), on: screen)

        XCTAssertEqual(flowsBuilt, 0, "no flow starts, so no merchant is contacted")
        XCTAssertEqual(screen.homeShown, 0)
        XCTAssertFalse(ExternalSendLauncher.isRoutePending)
    }

    /// Every entry that replaces the screen goes through the router: the root's pay and scanqr links and the entry
    /// held for the unlock, and the tab bar presents nothing for them itself.
    func testEveryEntryThatReplacesTheScreenGoesThroughTheRouter() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DashWallet/Sources/UI")
        let root = try String(contentsOf: sources.appendingPathComponent("RootNavigation/DWAppRootViewController.m"),
                              encoding: .utf8)
        let tabBar = try String(contentsOf: sources.appendingPathComponent("Main/MainTabbarController.swift"),
                                encoding: .utf8)
        for call in ["DWExternalSendLauncher routeLink:", "DWExternalSendLauncher routeScannerOn:",
                     "DWExternalSendLauncher routeScanned:"] {
            XCTAssertTrue(root.contains(call), call)
        }
        for bypass in ["performPayTo:", "presentScanned:", "mainController performScanQRCodeAction"] {
            XCTAssertFalse(root.contains(bypass), bypass)
        }
        for bypass in ["ExternalSendHostController.present(", "performPay(to:", "homeController?.performPay"] {
            XCTAssertFalse(tabBar.contains(bypass), bypass)
        }
    }

    /// Every place the root replaces the wallet's tab bar (both wipe paths, a network switch) resets the unlock
    /// holders, through one method, before it drops the tab bar.
    func testEveryBoundaryThatReplacesTheWalletResetsTheUnlockHolders() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DashWallet/Sources/UI")
        let root = try String(contentsOf: sources.appendingPathComponent("RootNavigation/DWAppRootViewController.m"),
                              encoding: .utf8)
        XCTAssertEqual(root.components(separatedBy: "_mainController = nil;").count - 1, 3)
        // Each boundary, from its start to the line that drops the tab bar, resets the holders.
        for boundary in ["currentNetworkDidChangeBlock = ^{", "- (void)didWipeWallet {",
                         "- (void)beginWipeWalletWithAuthorization:(DWSwiftDashSDKWalletWipeAuthorization)authorization {"] {
            let start = try XCTUnwrap(root.range(of: boundary), boundary).upperBound
            let end = try XCTUnwrap(root.range(of: "_mainController = nil;", range: start ..< root.endIndex), boundary)
            let window = root[start ..< end.lowerBound]
            XCTAssertFalse(window.contains("\n- ("), "\(boundary): the window left its method")
            let lines = window.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertTrue(lines.contains("[self resetUnlockHolders];") || lines.contains("[strongSelf resetUnlockHolders];"),
                          boundary)
        }
        let reset = try XCTUnwrap(root.range(of: "- (void)resetUnlockHolders {")).upperBound
        let bodyEnd = try XCTUnwrap(root.range(of: "\n}\n", range: reset ..< root.endIndex)).lowerBound
        let body = String(root[reset ..< bodyEnd])
        for holder in ["showsInvitationAfterUnlock = NO", "heldPaymentEntry = nil", "discardHeldNotice",
                       "cancelPendingRoute"] {
            XCTAssertTrue(body.contains(holder), holder)
        }
    }

    /// The clear of a route a wipe cancelled ends after a new route started on the new tab bar: it takes nothing,
    /// and the new route opens on the new tab bar.
    func testTheClearOfACancelledRouteTakesNoNewerRoute() async throws {
        let harness = makeHarness()
        let old = try entryScreen(harness)
        let replaced = try entryScreen(harness)
        _ = await presentSheet(on: old)
        _ = await presentSheet(on: replaced)

        route(.link(coreLink), on: old)
        ExternalSendLauncher.cancelPendingRoute()
        route(.link(coreLink), on: replaced)

        await eventually(replaced.presentedViewController is ExternalSendHostController, "the new route never opened")
        XCTAssertEqual(old.homeShown, 0, "the old tab bar's clear took nothing")
        XCTAssertFalse(old.presentedViewController is ExternalSendHostController)
    }

    /// Owner decision: the held invitation notice shows at an unlock only with no entry held or being routed and
    /// the app still unlocked; otherwise it stays held. The root's one presentation of it sits behind that check.
    func testTheInvitationNoticeShowsOnlyWithNoEntryHeldOrRouted() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DashWallet/Sources/UI")
        let root = try String(contentsOf: sources.appendingPathComponent("RootNavigation/DWAppRootViewController.m"),
                              encoding: .utf8)
        let check = try XCTUnwrap(root.range(of: "BOOL showsHeldNotice = "))
        let condition = root[check.upperBound...].prefix { $0 != ";" }
        for part in ["self.heldPaymentEntry == nil", "![self.model shouldShowLockScreen]",
                     "![DWExternalSendLauncher isRoutePending]"] {
            XCTAssertTrue(condition.contains(part), part)
        }
        let unlockPresentations = root.components(separatedBy: "presentHeldNoticeFrom:self]").count - 1
        XCTAssertEqual(unlockPresentations, 2, "one at the unlock, one when onboarding ends")
        let guarded = try XCTUnwrap(root.range(of: "if (showsHeldNotice) {\n                [DWInvitationEntry presentHeldNoticeFrom:self];"))
        XCTAssertGreaterThan(guarded.lowerBound, check.lowerBound)
    }

    /// Two clears at once run both continuations, once each, after one dismissal.
    func testTwoClearsAtOnceRunBothOnceTheModalsAreGone() async throws {
        let harness = makeHarness()
        let screen = try entryScreen(harness)
        _ = await presentSheet(on: screen)
        var ran: [Int] = []

        screen.clearModals { ran.append(1) }
        screen.clearModals { ran.append(2) }

        await eventually(ran.count == 2, "the clears never finished")
        XCTAssertEqual(ran, [1, 2])
        XCTAssertNil(screen.presentedViewController)
    }

    /// A Pay screen that defers payment requests to the unlock, as the lock screen does.
    private final class HeldForUnlockPay: DWBasePayViewController {
        override func defersPaymentRequests() -> Bool { true }
    }

    private final class FakePayModel: NSObject, DWPayModelProtocol {
        private(set) var nfcReads = 0
        var options: [DWPayOptionModel] { [] }
        var pasteboardPaymentInput: DWPaymentInput? { nil }
        func performNFCReading(completion: @escaping (DWPaymentInput) -> Void) { nfcReads += 1 }
        func payToAddress(from string: String, completion: @escaping (Bool) -> Void) {}
        func payToAddress(fromPasteboardAvailable completion: @escaping (Bool) -> Void) {}
        func paymentInput(with url: URL) -> DWPaymentInput { DWPaymentInputBuilder().paymentInput(with: url) }
    }

    /// A cancelled NFC read hands an empty input to the old processor off the main thread: it is not asked about a
    /// running send (which would trap off the main actor), as it carries no payment.
    func testAnEmptyNFCInputOffTheMainThreadIsNotChecked() async {
        let controller = PaymentController()
        // With an anchor, as on the Pay screens: the check would trap off the main actor if the input were asked.
        let provider = AnchorProvider()
        controller.presentationContextProvider = provider
        defer { withExtendedLifetime(provider) {} }
        let empty = DWPaymentInputBuilder().emptyPaymentInput(with: .NFC)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                controller.performPayment(with: empty)
                done.resume()
            }
        }
    }

    /// A payment-carrying input that reaches the old processor off the main thread is asked on the main thread:
    /// while a send runs it is refused with the Toast over the screen that asked.
    func testAPaymentOffTheMainThreadIsAskedOnTheMainThread() async throws {
        let first = makeHarness()
        let confirm = try await openConfirm(first)
        first.executor.holdsSend = true
        let sending = Task { await confirm.confirm() }
        addTeardownBlock { @MainActor in
            first.executor.releaseSend()
            await sending.value
        }
        for _ in 0 ..< 200 where !first.executor.isHoldingSend { await Task.yield() }
        let controller = PaymentController()
        let provider = AnchorProvider()
        controller.presentationContextProvider = provider
        let input = DWPaymentInputBuilder().paymentInput(with: try XCTUnwrap(URL(string: "dash:\(coreAddress)?amount=1")))
        try XCTSkipIf(input.parsedURI == nil && input.bip70Confirmation == nil, "the builder read no payment")

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                controller.performPayment(with: input)
                done.resume()
            }
        }
        for _ in 0 ..< 200 where provider.anchor.children.isEmpty { await Task.yield() }
        XCTAssertFalse(provider.anchor.children.isEmpty, "the refusal Toast went over the anchor")
        withExtendedLifetime((controller, provider)) {}
    }

    /// The app locked while the send ran with the host still up: its outcome waits for the unlock too, instead of
    /// showing (and opening the merchant's callback) under the lock window.
    func testAnOutcomeWhileLockedWithTheHostUpWaitsForTheUnlock() async throws {
        let savedMustWait = DetachedSendOutcomes.mustWait
        let savedCanShow = DetachedSendOutcomes.canShow
        DetachedSendOutcomes.resetForTests()
        DetachedSendOutcomes.mustWait = { true }
        DetachedSendOutcomes.canShow = { false }
        defer {
            DetachedSendOutcomes.mustWait = savedMustWait
            DetachedSendOutcomes.canShow = savedCanShow
            DetachedSendOutcomes.resetForTests()
        }
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        let host = ExternalSendHostController(flow: harness.flow)

        await confirm.confirm()

        XCTAssertEqual(DetachedSendOutcomes.pending.count, 1)
        withExtendedLifetime(host) {}
    }

    /// Only a running send keeps the flow: before Confirm's tap there is nothing to wait for.
    func testDetachBeforeTheSendStartsDoesNothing() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)
        XCTAssertFalse(harness.flow.isSending)

        harness.flow.detach()
        harness.executor.sendOutcome = .notSent(.offline)
        await confirm.confirm()

        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// Retry moves the same flow from Send failed back to Send inside the same host: the end after it lands on the
    /// host's origin, here the profile that presented it, which stays (pay-contact-from-profile AC-03).
    func testAnEndAfterRetryLandsOnTheHostsOrigin() async throws {
        let harness = makeHarness()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let profile = UIViewController()
        root.present(profile, animated: false)
        await eventually(root.presentedViewController === profile && !profile.isBeingPresented, "profile shown")
        let host = ExternalSendHostController(flow: harness.flow, origin: .presenter)
        profile.present(host, animated: false)
        await eventually(profile.presentedViewController === host && !host.isBeingPresented, "host shown")
        var reported: [ExternalSendFlow.Finish?] = []
        let ended = expectation(description: "onEnd")
        host.onEnd = { reported.append($0); ended.fulfill() }

        harness.executor.sendOutcome = .notSent(.rejected)
        let send = try await openSend(harness)
        await send.proceed()
        await harness.flow.confirmViewModel?.confirm()
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        harness.flow.retryFromSendFailed()
        XCTAssertEqual(harness.flow.step, .send)
        harness.executor.sendOutcome = .inFlight
        await send.proceed()
        await harness.flow.confirmViewModel?.confirm()

        await fulfillment(of: [ended], timeout: 10)
        XCTAssertEqual(reported.count, 1)
        XCTAssertIdentical(root.presentedViewController, profile, "the profile stays under the end")
        XCTAssertNil(profile.presentedViewController, "the host is gone")
        window.isHidden = true
    }

    func testIdentityNotFoundOpensSendFailedNotTheInProgressToast() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.identityNotFound)
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        guard case .sendFailed(let content) = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        XCTAssertEqual(content.reason, NotSentReason.identityNotFound.localizedMessage)
        XCTAssertTrue(harness.finishes.all.isEmpty, "no Send in progress Toast")
    }

    func testRetryOnSendFailedReturnsToTheSameSendWithTheSameRequest() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.rejected)
        let send = try await openSend(harness)
        await send.proceed()
        await harness.flow.confirmViewModel?.confirm()

        harness.flow.retryFromSendFailed()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertIdentical(harness.flow.sendViewModel, send)
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertEqual(send.source, .core)
        XCTAssertTrue(send.isContinueEnabled, "Continue prepares again")
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// Close on Send failed, from a host over the profile: the opener hears the end once the host is gone, ended then
    /// settled, and the profile stays (re-review P2).
    func testCloseOnSendFailedOverTheProfileReportsTheEndOnce() async throws {
        let harness = makeHarness()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let profile = UIViewController()
        root.present(profile, animated: false)
        await eventually(root.presentedViewController === profile && !profile.isBeingPresented, "profile shown")
        let host = ExternalSendHostController(flow: harness.flow, origin: .presenter)
        profile.present(host, animated: false)
        await eventually(profile.presentedViewController === host && !host.isBeingPresented, "host shown")
        var events: [ExternalSendHostController.EndReport.Event] = []
        host.onEnd = { events.append(.ended($0)) }
        host.onSettled = { events.append(.settled) }

        harness.executor.sendOutcome = .notSent(.failed)
        let confirm = try await openConfirm(harness)
        await confirm.confirm()
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        harness.flow.closeFromSendFailed()

        await eventually(events.count == 2, "ended and settled")
        XCTAssertEqual(events, [.ended(.closed), .settled])
        XCTAssertIdentical(root.presentedViewController, profile, "the profile stays under the end")
        XCTAssertNil(profile.presentedViewController, "the host is gone")
        window.isHidden = true
    }

    func testCloseOnSendFailedClosesTheFlow() async throws {
        let harness = makeHarness()
        harness.executor.sendOutcome = .notSent(.failed)
        let confirm = try await openConfirm(harness)
        await confirm.confirm()

        harness.flow.closeFromSendFailed()

        XCTAssertEqual(harness.finishes.all, [.closed])
    }

    // MARK: - Payment request callback (the link's sender=)

    func testAScannedLinksSenderReachesNeitherTheFetchNorTheDestination() async throws {
        let harness = makeHarness(fetchResult: .success(details()))

        await scan(harness, "dash:?r=\(requestURL.absoluteString)&sender=merchantapp")

        XCTAssertEqual(harness.fetcher.callbackSchemes, [nil])
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        XCTAssertNil(harness.executor.preparedDestinations.last?.callbackScheme)
    }

    func testTheCallbackSchemeOfALinkAnotherAppOpenedReachesTheFetchAndTheDestination() async throws {
        let harness = makeHarness(fetchResult: .success(details()))

        await scan(harness, "dash:?r=\(requestURL.absoluteString)&sender=merchantapp", openedByApp: true)

        XCTAssertEqual(harness.fetcher.callbackSchemes, ["merchantapp"])
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        XCTAssertEqual(harness.executor.preparedDestinations.last?.callbackScheme, "merchantapp")
    }

    func testASuccessfulPaymentRequestSendFinishesWithTheMerchantCallbackURL() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let callback = URL(fileURLWithPath: "/callback/paid")
        paymentRequests.callbackURL = callback
        let fetched = details()
        let harness = makeHarness(fetchResult: .success(fetched),
                                  executor: executor(paymentRequestSend: paymentRequests))

        await scan(harness, "dash:?r=\(requestURL.absoluteString)&sender=merchantapp", openedByApp: true)
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        await send.proceed()
        let confirm = try XCTUnwrap(harness.flow.confirmViewModel)
        await confirm.confirm()

        XCTAssertEqual(harness.fetcher.callbackSchemes, ["merchantapp"], "the fetched request carries the scheme")
        XCTAssertIdentical(paymentRequests.prepared.first, fetched.confirmation, "that request reaches the seam")
        XCTAssertEqual(paymentRequests.sentCount, 1)
        XCTAssertEqual(harness.finishes.all, [.success(
            .transactionDetails, txidWire: Data(repeating: 0xb2, count: 32), callbackURL: callback)])
    }

    // MARK: - Payment request: one fetch from open to broadcast

    /// Confirm and the send read the request fetched at open: it is not fetched again, and the outputs built and
    /// signed are the ones of the request Confirm shows.
    func testAPaymentRequestIsFetchedOnceAndTheSendBuildsTheRequestConfirmShows() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let fetched = details()
        let harness = makeHarness(fetchResult: .success(fetched),
                                  executor: executor(paymentRequestSend: paymentRequests))

        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let confirmedConfirm = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmedConfirm)
        await confirm.confirm()

        XCTAssertEqual(harness.fetcher.fetched, [requestURL], "one fetch from open to broadcast")
        XCTAssertEqual(paymentRequests.prepared.count, 1)
        let built = try XCTUnwrap(paymentRequests.prepared.first)
        XCTAssertIdentical(built, fetched.confirmation, "Confirm and the send read the same request")
        XCTAssertEqual(built.confirmation.recipients.map { $0.address }, [coreAddress])
        XCTAssertEqual(built.confirmation.recipients.map { $0.amount }, [oneDash * 3 / 2])
        XCTAssertEqual(paymentRequests.sentCount, 1)
    }

    /// The request's single-use claim stays taken once its broadcast was attempted, so Retry fetches the request
    /// again: Confirm shows and the send builds the new one, from the same source and for the same amount.
    func testARetryAfterNotSentFetchesTheRequestAgainAndBuildsTheNewOne() async throws {
        let paymentRequests = FakePaymentRequestSend()
        paymentRequests.sendError = SwiftDashSDKTransactionSender.SendError.transactionRejected(
            txid: "t", reason: "bad-txns")
        let attempted = details()
        let harness = makeHarness(fetchResult: .success(attempted),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let confirmedFirst = try await confirmThroughTheFlow(harness)
        let first = try XCTUnwrap(confirmedFirst)
        await first.confirm()
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        let refetched = details()
        harness.fetcher.result = .success(refetched)
        paymentRequests.sendError = nil
        let attemptedSend = try XCTUnwrap(harness.flow.sendViewModel)

        harness.flow.retryFromSendFailed()
        await eventually(harness.flow.step == .send, "Retry never returned to Send")
        XCTAssertTrue(attemptedSend.isClosed, "the Send the new request replaces stops its reads")
        let confirmedAgain = try await confirmThroughTheFlow(harness)
        let again = try XCTUnwrap(confirmedAgain)
        await again.confirm()

        XCTAssertEqual(harness.fetcher.fetched, [requestURL, requestURL], "Retry fetches the request again")
        XCTAssertEqual(paymentRequests.prepared.count, 2)
        XCTAssertIdentical(paymentRequests.prepared.last, refetched.confirmation,
                           "the new request, not the one already attempted")
        XCTAssertEqual(harness.flow.sendViewModel?.source, .core)
        XCTAssertEqual(harness.flow.sendViewModel?.amountDuffs, oneDash * 3 / 2)
        XCTAssertEqual(paymentRequests.sentCount, 2)
    }

    /// A payment request refused before its PIN (offline here) was given back: Send failed says why, and Retry goes
    /// back to Send with the same request, fetching nothing (offline, a fetch would only fail).
    func testARetryAfterARefusalBeforeThePINReturnsToSendWithoutFetching() async throws {
        let paymentRequests = FakePaymentRequestSend()
        paymentRequests.prepareError = NSError(
            domain: WalletSendService.errorDomain, code: WalletSendService.ErrorCode.offline.rawValue)
        let attempted = details()
        let harness = makeHarness(fetchResult: .success(attempted),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        _ = try await confirmThroughTheFlow(harness)
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }

        harness.flow.retryFromSendFailed()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertFalse(harness.flow.isRefetchingRequest)
        XCTAssertEqual(harness.fetcher.fetched, [requestURL], "Retry fetched nothing")
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        await confirm.confirm()
        XCTAssertIdentical(paymentRequests.prepared.last, attempted.confirmation, "the same request, built again")
        XCTAssertEqual(paymentRequests.sentCount, 1)
    }

    /// Retry builds a payment request again as it is only after a refusal that passes by itself and gave its claim
    /// back; an expired request, one refused itself (another network), any other failure, or a held claim fetch anew.
    func testRetryFetchesTheRequestAgainUnlessAPassingRefusalGaveItBack() throws {
        let box = BIP70ConfirmationBox.fixture(address: coreAddress, amount: oneDash)
        let request = SendAmountRequest(
            route: .coreToCore,
            destination: Destination(type: .paymentRequest, text: coreAddress, paymentRequestURL: requestURL,
                                     verifiedRequest: box),
            amount: oneDash, isMax: false, isOwnIdentityDestination: false)
        typealias Flow = ExternalSendFlow
        XCTAssertFalse(Flow.failedRequestNeedsRefetch(.notSent(.offline), request: request))
        XCTAssertFalse(Flow.failedRequestNeedsRefetch(.notSent(.earlierPaymentPending), request: request))
        for outcome in [SendOutcome.notSent(.expired), .notSent(.failed), .notSent(.rejected), .inFlight] {
            XCTAssertTrue(Flow.failedRequestNeedsRefetch(outcome, request: request), "\(outcome)")
        }
        try box.confirmation.sendGuard.begin()
        XCTAssertTrue(Flow.failedRequestNeedsRefetch(.notSent(.offline), request: request), "a held claim")
        box.confirmation.sendGuard.reset()
    }

    /// O14: the Send-failed sheet is on screen when Retry's fetch fails, so the error shows there; nothing is presented
    /// over the sheet. A new Retry clears it.
    func testARetryWhoseFetchFailsShowsTheErrorOnTheSendFailedSheet() async throws {
        let paymentRequests = FakePaymentRequestSend()
        paymentRequests.sendError = SwiftDashSDKTransactionSender.SendError.transactionRejected(
            txid: "t", reason: "bad-txns")
        let harness = makeHarness(fetchResult: .success(details()),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        await confirm.confirm()
        harness.fetcher.result = .failure(FakeFetchError(message: "Request expired"))

        harness.flow.retryFromSendFailed()
        await eventually(!harness.flow.isRefetchingRequest, "Retry never finished")

        XCTAssertEqual(harness.flow.retryFailure, requestExpired)
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("the sheet stays: \(String(describing: harness.flow.step))")
        }
        XCTAssertTrue(harness.finishes.requestFailures.isEmpty, "no alert over the sheet")
        XCTAssertTrue(harness.finishes.all.isEmpty)
        XCTAssertEqual(paymentRequests.prepared.count, 1, "nothing is built from the attempted request")

        harness.fetcher.result = .success(details())
        harness.flow.retryFromSendFailed()
        XCTAssertNil(harness.flow.retryFailure, "a new Retry clears the error")
    }

    /// While Retry fetches the request again the flow reports it, so Retry shows its progress; closing the sheet
    /// meanwhile cancels the fetch, and a fetch that returns afterwards opens nothing.
    func testARetryFetchIsReportedAndClosingDuringItOpensNothing() async throws {
        let paymentRequests = FakePaymentRequestSend()
        paymentRequests.sendError = SwiftDashSDKTransactionSender.SendError.transactionRejected(
            txid: "t", reason: "bad-txns")
        let harness = makeHarness(fetchResult: .success(details()),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        await confirm.confirm()
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        harness.fetcher.result = .success(details())
        harness.fetcher.holds = true

        harness.flow.retryFromSendFailed()
        await eventually(harness.fetcher.isHolding, "Retry never fetched")
        XCTAssertTrue(harness.flow.isRefetchingRequest)

        harness.flow.closeFromSendFailed()
        XCTAssertFalse(harness.flow.isRefetchingRequest)
        harness.fetcher.release()
        for _ in 0 ..< 50 { try? await Task.sleep(nanoseconds: 2_000_000) }

        XCTAssertNotEqual(harness.flow.step, .send, "a closed flow does not open Send")
        XCTAssertEqual(harness.finishes.all, [.closed])
    }

    func testAPlainSendHasNoCallbackURL() async throws {
        let harness = makeHarness()
        let confirm = try await openConfirm(harness)

        await confirm.confirm()

        guard case .success(_, _, let callback)? = harness.finishes.all.first else {
            return XCTFail("expected success, got \(harness.finishes.all)")
        }
        XCTAssertNil(callback)
    }

    // MARK: - Select source

    func testPickingASourceInSelectSourceChangesTheSourceOnSend() async throws {
        let harness = makeHarness()
        let send = try await openSend(harness)
        XCTAssertEqual(send.source, .core)

        await harness.flow.showSelectSource()
        let select = try XCTUnwrap(harness.flow.selectSourceViewModel)
        XCTAssertEqual(harness.flow.step, .selectSource)
        select.tap(.platform)

        await eventually(send.source == .platform, "the pick never reached Send")
        XCTAssertEqual(harness.flow.step, .send)
    }

    /// The sheet shows at once with its loading state and loads its rows once per From tap.
    func testSelectSourceIsShownAtOnceAndLoadsOncePerTap() async throws {
        let harness = makeHarness()
        _ = try await openSend(harness)
        harness.identity.holds = true
        let before = harness.identity.reads

        let showing = Task { await harness.flow.showSelectSource() }
        for _ in 0 ..< 200 where !harness.identity.isHolding { await Task.yield() }
        XCTAssertTrue(harness.identity.isHolding)
        XCTAssertEqual(harness.flow.step, .selectSource, "shown before its rows are read")
        XCTAssertEqual(harness.flow.selectSourceViewModel?.isLoading, true)

        harness.identity.release()
        await showing.value
        XCTAssertEqual(harness.flow.selectSourceViewModel?.isLoading, false)
        XCTAssertEqual(harness.flow.selectSourceViewModel?.rows.count, 3)
        XCTAssertEqual(harness.identity.reads - before, 1, "one identity read: one load")
    }

    func testSelectSourceOffersNothingTheDestinationCannotUse() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.flow.start()
        await harness.flow.start(destination: paymentRequestDestination)
        _ = try XCTUnwrap(harness.flow.sendViewModel)

        await harness.flow.showSelectSource()

        let rows = try XCTUnwrap(harness.flow.selectSourceViewModel?.rows)
        XCTAssertEqual(rows.filter(\.isSelectable).map(\.source), [.core])
    }

    /// Address is a step of the Payments sheet: back returns to the Send menu, not out of Payments (SCR-02).
    func testBackFromAddressReturnsToTheSendMenu() {
        let harness = makeHarness()
        harness.flow.start()

        harness.flow.backFromAddress()

        XCTAssertEqual(harness.finishes.all, [.backToMenu])
    }

    func testBackFromSendStillReturnsToAddress() async throws {
        let harness = makeHarness()
        _ = try await openSend(harness)

        harness.flow.backFromSend()

        XCTAssertEqual(harness.flow.step, .address)
        XCTAssertTrue(harness.finishes.all.isEmpty)
    }

    /// Back from Send shows the entry Continue handed on again: Continue goes on with it, unedited.
    func testContinueGoesOnAgainAfterBackFromSendWithoutAnEdit() async throws {
        let harness = makeHarness()
        let first = try await openSend(harness)
        harness.flow.backFromSend()

        let address = try XCTUnwrap(harness.flow.addressViewModel)
        XCTAssertTrue(address.canContinue)
        await address.continueTapped()

        XCTAssertEqual(harness.flow.step, .send)
        let again = try XCTUnwrap(harness.flow.sendViewModel)
        XCTAssertFalse(again === first, "a new Send for the same entry")
    }

    /// A payment request that could not be fetched leaves the holder on Address with the link it entered: Continue
    /// fetches it again, unedited.
    func testContinueGoesOnAgainAfterAPaymentRequestFailureWithoutAnEdit() async throws {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))
        harness.flow.start()
        let address = try XCTUnwrap(harness.flow.addressViewModel)
        address.setText("dash:?r=\(requestURL.absoluteString)")
        await address.continueTapped()
        await eventually(!harness.finishes.requestFailures.isEmpty, "the request never failed")
        await eventually(address.canContinue, "Continue stayed off on the unchanged link")

        harness.fetcher.result = .success(details())
        await address.continueTapped()

        await eventually(harness.flow.sendViewModel != nil, "Continue never fetched the request again")
        XCTAssertEqual(harness.fetcher.fetched, [requestURL, requestURL])
    }

    /// Closing the host while Confirm is ready discards its prepared send once, which gives a payment request's
    /// single-use claim back, and the Confirm left behind sends nothing.
    func testClosingWithConfirmReadyDiscardsItsSendAndItCannotSend() async throws {
        let paymentRequests = FakePaymentRequestSend()
        let harness = makeHarness(fetchResult: .success(details()),
                                  executor: executor(paymentRequestSend: paymentRequests))
        await scan(harness, "dash:?r=\(requestURL.absoluteString)")
        let confirmed = try await confirmThroughTheFlow(harness)
        let confirm = try XCTUnwrap(confirmed)
        XCTAssertEqual(confirm.state, .ready)

        harness.flow.close()
        await confirm.confirm()

        XCTAssertEqual(paymentRequests.releases, 1, "the prepared send is discarded once")
        XCTAssertEqual(paymentRequests.sentCount, 0, "a Confirm left by Close sends nothing")
        XCTAssertEqual(harness.finishes.all, [.closed])
    }

    // MARK: - A contact payment back on Send (AC-06, AC-13, AC-14, SCR-04 «returned»)

    private func openContactSend(_ harness: Harness) async throws -> SendAmountViewModel {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          createdAt: Date(timeIntervalSince1970: 1))
        await harness.flow.start(destination: Destination(contact: try XCTUnwrap(ContactTarget(contact: contact))))
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        return send
    }

    /// Waits until `done` holds, for up to 5 s of wall time (a busy test host cannot outrun it).
    private func settle(_ send: SendAmountViewModel, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    // MARK: - «Pay via Core» (pay-contact-from-profile AC-05, AC-06)

    /// The payer's tap ends the flow once with the contact and the amount; nothing prepared stays and nothing is
    /// reported after it.
    func testPayViaCoreEndsTheContactPaymentOnceWithTheAmount() async throws {
        let harness = makeHarness(balances: [.shielded: 3 * oneDash])
        let send = try await openContactSend(harness)
        await send.setAmountText("0.5")
        harness.executor.contactRefusal = .notPublished
        await send.proceed()

        harness.flow.payViaCore(duffs: oneDash / 2)
        harness.flow.close()
        harness.flow.payViaCore(duffs: oneDash)

        let target = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))))
        XCTAssertEqual(harness.finishes.all, [.payViaCore(target, duffs: oneDash / 2)])
        XCTAssertNil(harness.flow.confirmViewModel)
    }

    /// After Max the Core payment opens with no amount: Core works out its own maximum.
    func testPayViaCoreCarriesNoAmountAfterMax() async throws {
        let harness = makeHarness(balances: [.shielded: 3 * oneDash])
        _ = try await openContactSend(harness)

        harness.flow.payViaCore(duffs: nil)

        guard case .payViaCore(_, let duffs) = harness.finishes.all.first else {
            return XCTFail("\(harness.finishes.all)")
        }
        XCTAssertNil(duffs)
    }

    /// Only a contact payment can be carried to Core; a payment to an address ends nothing.
    func testPayViaCoreDoesNothingForAPaymentThatIsNotToAContact() async throws {
        let harness = makeHarness()
        _ = try await openSend(harness)

        harness.flow.payViaCore(duffs: oneDash)

        XCTAssertTrue(harness.finishes.all.isEmpty)
        XCTAssertEqual(harness.flow.step, .send)
    }

    /// Continue's prepare refused the contact payment: the flow returns to the same Send, which shows the refusal
    /// with the amount kept.
    func testAContactRefusedAtContinueShowsTheRefusalOnSend() async throws {
        let harness = makeHarness(balances: [.shielded: 3 * oneDash])
        let send = try await openContactSend(harness)
        await send.setAmountText("0.5")
        harness.executor.contactRefusal = .notPublished
        await send.proceed()

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertIdentical(harness.flow.sendViewModel, send)
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertEqual(send.amountErrorMessage, ContactPrepareRefusal.notPublished.message(to: "alice"))
        XCTAssertEqual(send.amountDuffs, oneDash / 2)
    }

    /// Confirm found the plan changed: the flow returns to the same Send, which reads the balance again and offers
    /// the same amount for a new review, with no text.
    func testAContactPaymentWhosePlanChangedReturnsToSendReadyToReviewAgain() async throws {
        let harness = makeHarness(balances: [.shielded: 3 * oneDash])
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let send = try await openContactSend(harness)
        await send.setAmountText("0.5")
        await send.proceed()
        let reads = harness.balances.reads
        await harness.flow.confirmViewModel?.confirm()
        await settle(send) { harness.balances.reads > reads && send.isContinueEnabled }

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertIdentical(harness.flow.sendViewModel, send)
        XCTAssertGreaterThan(harness.balances.reads, reads, "the balance is read again")
        XCTAssertEqual(send.amountDuffs, oneDash / 2)
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertTrue(send.isContinueEnabled)
    }

    /// A Max returned after the plan changed is planned again and sent as a Max, never as the old number.
    func testAContactMaxWhosePlanChangedIsPlannedAgain() async throws {
        let planner = FakeSweepPlanner(SendMaxPlan(duffs: 2 * oneDash, sweepCredits: 2 * oneDash * 1000 + 500))
        let harness = makeHarness(balances: [.shielded: 3 * oneDash], maxPlanner: planner)
        harness.executor.sendOutcome = .notSent(.balanceChanged)
        let send = try await openContactSend(harness)
        await send.tapMax()
        await send.proceed()
        planner.plan = SendMaxPlan(duffs: oneDash, sweepCredits: oneDash * 1000 + 500)
        await harness.flow.confirmViewModel?.confirm()
        await settle(send) { send.amountDuffs == oneDash && send.isContinueEnabled }

        XCTAssertEqual(send.amountDuffs, oneDash)
        await send.proceed()
        XCTAssertEqual(harness.executor.preparedMax.last?.isMax, true)
        XCTAssertEqual(harness.executor.preparedMax.last?.sweepCredits, oneDash * 1000 + 500)
    }

    /// Retry from Send failed for a contact: Send reads the source again and a Max is planned again (AC-13, AC-17).
    func testRetryForAContactReadsTheSourceAgainAndPlansAMaxAgain() async throws {
        let planner = FakeSweepPlanner(SendMaxPlan(duffs: 2 * oneDash, sweepCredits: 2 * oneDash * 1000 + 500))
        let harness = makeHarness(balances: [.shielded: 3 * oneDash], maxPlanner: planner)
        harness.executor.sendOutcome = .notSent(.rejected)
        let send = try await openContactSend(harness)
        await send.tapMax()
        await send.proceed()
        await harness.flow.confirmViewModel?.confirm()
        guard case .sendFailed = harness.flow.step else {
            return XCTFail("expected sendFailed, got \(String(describing: harness.flow.step))")
        }
        planner.plan = SendMaxPlan(duffs: oneDash, sweepCredits: oneDash * 1000 + 500)
        let reads = harness.balances.reads

        harness.flow.retryFromSendFailed()
        await settle(send) { send.amountDuffs == oneDash && send.isContinueEnabled }

        XCTAssertEqual(harness.flow.step, .send)
        XCTAssertGreaterThan(harness.balances.reads, reads, "the balance is read again")
        XCTAssertEqual(send.amountDuffs, oneDash)
        XCTAssertTrue(send.isContinueEnabled)
    }

    /// A contact's Send was opened from the contact: Back leaves the flow, never to an Address it did not show
    /// (SCR-04).
    func testBackFromAContactsSendLeavesTheFlow() async throws {
        let harness = makeHarness()
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          createdAt: Date(timeIntervalSince1970: 1))
        await harness.flow.start(destination: Destination(contact: try XCTUnwrap(ContactTarget(contact: contact))))
        XCTAssertEqual(harness.flow.step, .send)

        harness.flow.backFromSend()

        XCTAssertEqual(harness.finishes.all, [.backToMenu])
    }

    /// The request behind a resolved link is fetched in a task the flow keeps; leaving Address meanwhile cancels it,
    /// so a fetch that returns afterwards does not open Send on a finished flow.
    func testLeavingAddressWhileTheRequestIsFetchedOpensNothingWhenItReturns() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.fetcher.holds = true
        harness.flow.start()
        harness.flow.addressViewModel?.setText("dash:?r=\(requestURL.absoluteString)")
        await harness.flow.addressViewModel?.continueTapped()
        await eventually(harness.fetcher.isHolding, "the request was never fetched")

        harness.flow.backFromAddress()
        harness.fetcher.release()
        for _ in 0 ..< 50 { try? await Task.sleep(nanoseconds: 2_000_000) }

        XCTAssertNil(harness.flow.sendViewModel, "a finished flow does not open Send")
        XCTAssertEqual(harness.finishes.all, [.backToMenu])
    }

    /// O13: once the flow ended (here on a sent Core payment whose transaction details the holder swiped away), no
    /// step entry runs: Continue prepares nothing, and Back, Select source and Retry move no step.
    func testNoStepEntryRunsAfterTheFlowEnded() async throws {
        let harness = makeHarness()
        let send = try await openSend(harness)
        await send.proceed()
        let confirm = try XCTUnwrap(harness.flow.confirmViewModel)
        await confirm.confirm()
        XCTAssertEqual(harness.finishes.all.count, 1)
        let stepAfterEnd = harness.flow.step
        let preparedBefore = harness.executor.preparedDestinations.count

        await send.proceed()
        harness.flow.backFromSend()
        await harness.flow.showSelectSource()
        harness.flow.closeSelectSource()
        harness.flow.retryFromSendFailed()
        harness.flow.start()
        await harness.flow.start(destination: Destination(type: .coreAddress, text: coreAddress))

        XCTAssertEqual(harness.executor.preparedDestinations.count, preparedBefore, "Continue prepared again")
        XCTAssertNil(harness.flow.confirmViewModel)
        XCTAssertEqual(harness.flow.step, stepAfterEnd)
        XCTAssertEqual(harness.finishes.all.count, 1)
    }

    /// O15: a close in the same turn as the open, before its task ran, starts no fetch and opens no Send.
    func testClosingInTheSameTurnAsAnOpenFetchesAndOpensNothing() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        let input = try XCTUnwrap(scanInput("dash:?r=\(requestURL.absoluteString)"))

        let opening = harness.flow.open(input)
        harness.flow.close()
        await opening?.value

        XCTAssertTrue(harness.fetcher.fetched.isEmpty, "\(harness.fetcher.fetched)")
        XCTAssertNil(harness.flow.sendViewModel)
        XCTAssertEqual(harness.finishes.all, [.closed])
    }

    /// O13: the transaction details cannot be swiped away past the flow's Close, which ends it.
    func testTheTransactionDetailsArePresentedFullScreen() {
        let controller = UIViewController()
        ExternalSendHostController.presentsTransactionDetails(controller)
        XCTAssertEqual(controller.modalPresentationStyle, .fullScreen)
    }

    /// Pushed on the Payments landing's navigation stack, the host keeps the UIKit bar down: its screens draw their own.
    /// Every `UIHostingController` adopts `NavigationBarDisplayable` with the bar hidden (`POIDetailsViewController`).
    func testTheHostPushedOnTheLandingShowsNoSecondNavigationBar() {
        let landing = UIViewController()
        let navigation = BaseNavigationController(rootViewController: landing)
        let host = ExternalSendHostController(flow: makeHarness().flow)

        navigation.pushViewController(host, animated: false)
        navigation.navigationController(navigation, willShow: host, animated: false)

        XCTAssertTrue(navigation.isNavigationBarHidden)
        XCTAssertNil(host.navigationItem.leftBarButtonItem, "no UIKit back button over the screen's own")
    }

    /// The send details cannot be swiped away either, and their Close runs the closure the host gives them
    /// (`dismissAll`, which ends the flow; the Maestro flow checks Close returns to Home).
    func testTheSendDetailsAreFullScreenAndCloseRunsTheHostsClose() {
        var closes = 0
        let details = SendSuccessDetails(
            amountDuffs: 1, isAmountEstimate: false, amountAccessibilityText: "", fiatText: nil, fromText: "",
            toText: "", feeText: nil, feeAccessibilityText: "", date: Date(timeIntervalSince1970: 0), dateText: "")
        let controller = ExternalSendHostController.sendDetailsController(details) { closes += 1 }

        XCTAssertEqual(controller.modalPresentationStyle, .fullScreen)
        XCTAssertEqual(controller.rootView.details, details)
        controller.rootView.onClose()
        XCTAssertEqual(closes, 1)
    }

    func testClosingTheFlowFromAddressFinishesWithClosed() {
        let harness = makeHarness()
        harness.flow.start()

        harness.flow.close()

        XCTAssertEqual(harness.finishes.all, [.closed])
    }

    // MARK: - One lifecycle owner (ADR-0013)

    /// The host forwards every dismissal to `close()`, including the one a finish of its own caused: the flow has
    /// ended by then, so nothing is reported twice.
    func testCloseAfterTheFlowFinishedReportsNothingMore() {
        let harness = makeHarness()
        harness.flow.start()

        harness.flow.backFromAddress()
        harness.flow.close()
        harness.flow.close()

        XCTAssertEqual(harness.finishes.all, [.backToMenu])
    }

    /// The host closed while a scanned request is still fetched: the opening ends at once, not when the fetch
    /// returns, so the next scan or link is not refused; the fetch is cancelled and a late answer opens nothing.
    func testClosingMidOpenReleasesTheOpeningAtOnceAndCancelsTheFetch() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.fetcher.holds = true
        let input = try XCTUnwrap(scanInput("dash:?r=\(requestURL.absoluteString)"))

        let opening = harness.flow.open(input)
        XCTAssertTrue(harness.flow.isOpening, "opening from the call on, before the host is on screen")
        XCTAssertNil(harness.flow.open(input), "a second scan meanwhile starts nothing")
        await eventually(harness.fetcher.isHolding, "the request was never fetched")

        harness.flow.close()

        XCTAssertFalse(harness.flow.isOpening, "released by the close, while the fetch is still out")
        harness.fetcher.release()
        await opening?.value
        XCTAssertEqual(harness.fetcher.cancelledFetches, 1, "the fetch saw the cancellation")
        XCTAssertNil(harness.flow.sendViewModel, "a closed flow does not open Send")
        XCTAssertEqual(harness.finishes.all, [.closed])
        XCTAssertNil(harness.flow.open(input), "a closed flow opens nothing")
    }

    /// A request failure is recoverable: the opening is released, Address stays open and an Identity ID entered as
    /// the correction opens Send.
    func testARequestFailedOnAScanThenAnIdentityIDCorrectionOpensSend() async throws {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))
        harness.lookup.results = [.found(foundRecipient)]

        let accepted = await scan(harness, "dash:?r=\(requestURL.absoluteString)")

        XCTAssertTrue(accepted)
        XCTAssertEqual(harness.finishes.requestFailures, [requestExpired])
        XCTAssertTrue(harness.finishes.all.isEmpty, "a request failure does not end the flow")
        XCTAssertFalse(harness.flow.isOpening, "the failed open released the opening")
        XCTAssertEqual(harness.flow.step, .address)

        harness.flow.addressViewModel?.setText(identityID)
        await harness.flow.addressViewModel?.continueTapped()

        await eventually(harness.flow.sendViewModel != nil, "the corrected entry never opened Send")
        XCTAssertEqual(harness.flow.sendViewModel?.recipientName, alice)
    }

    /// A request failure ends only the open it belongs to: a scan opened right after the failure keeps its opening
    /// until it is done, however late the failed open ends.
    func testARequestFailureOfOneOpenDoesNotReleaseTheOpeningOfANewerOpen() async throws {
        let harness = makeHarness(fetchResult: .failure(FakeFetchError(message: "Request expired")))
        let input = try XCTUnwrap(scanInput("dash:?r=\(requestURL.absoluteString)"))
        let flow = harness.flow
        let fetcher = harness.fetcher
        var newer: Task<Void, Never>?
        flow.onRequestFailed = { _ in
            guard newer == nil else { return }
            fetcher.holds = true
            fetcher.result = .success(self.details())
            newer = flow.open(input)
        }

        await flow.open(input)?.value

        XCTAssertNotNil(newer, "the newer scan opened after the failure")
        await eventually(fetcher.isHolding, "the newer request was never fetched")
        XCTAssertTrue(flow.isOpening, "the failed open does not release the newer open's opening")

        fetcher.release()
        await newer?.value
        XCTAssertFalse(flow.isOpening, "the newer open released its own opening")
        XCTAssertEqual(flow.step, .send)
    }

    /// The live fetch answers a cancellation at once, even though the BIP70 fetch it started never calls back, and a
    /// late answer afterwards is dropped.
    func testTheLiveFetchEndsOnCancellationWithoutWaitingForTheAnswer() async throws {
        var answer: ((BIP70ConfirmationBox?, Error?) -> Void)?
        let fetcher = LivePaymentRequestFetcher(start: { _, _, completion in answer = completion })

        let fetch = Task { try await fetcher.fetch(url: requestURL, callbackScheme: nil) }
        await eventually(answer != nil, "the fetch never started")
        fetch.cancel()

        do {
            _ = try await fetch.value
            XCTFail("a cancelled fetch returned details")
        } catch {
            XCTAssertTrue(error is CancellationError, "got \(error)")
        }
        answer?(nil, FakeFetchError(message: "late"))
    }

    func testTheLiveFetchReturnsTheVerifiedRequest() async throws {
        let box = BIP70ConfirmationBox.fixture(address: coreAddress, amount: oneDash, isSecure: true)
        let fetcher = LivePaymentRequestFetcher(start: { _, _, completion in completion(box, nil) })

        let details = try await fetcher.fetch(url: requestURL, callbackScheme: nil)

        XCTAssertEqual(details.address, coreAddress)
        XCTAssertEqual(details.amountDuffs, oneDash)
    }

    // MARK: - O42: Address shows what a scan or link opened

    func testBackFromAScannedLinkShowsItOnAddressAndContinueReopensItWhole() async throws {
        let harness = makeHarness(fetchResult: .success(details()))
        harness.flow.start()
        harness.flow.addressViewModel?.setText(coreAddress)

        _ = await scan(harness, "dash:\(platformAddress)?amount=1&label=Shop")
        XCTAssertNotNil(harness.flow.sendViewModel)
        harness.flow.backFromSend()

        let address = try XCTUnwrap(harness.flow.addressViewModel)
        XCTAssertEqual(address.text, platformAddress, "the scanned destination, not the earlier typed one")
        XCTAssertTrue(address.canContinue)
        await address.continueTapped()
        let send = try XCTUnwrap(harness.flow.sendViewModel)
        await send.load()
        XCTAssertEqual(send.amountDuffs, oneDash, "with the link's amount")
        XCTAssertEqual(send.destinationLabel, "Unverified recipient: Shop")
    }
}

// MARK: - Fakes

private struct FakeFetchError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
private final class FakePaymentRequests: PaymentRequestFetching {
    var result: Result<PaymentRequestDetails, Error> = .failure(FakeFetchError(message: "no request queued"))
    /// When set, a fetch suspends until `release`, so what shows during it can be observed.
    var holds = false
    private(set) var fetched: [URL] = []
    private(set) var callbackSchemes: [String?] = []
    private var held: CheckedContinuation<Void, Never>?

    var isHolding: Bool { held != nil }

    /// Fetches that found their task cancelled once released.
    private(set) var cancelledFetches = 0

    func fetch(url: URL, callbackScheme: String?) async throws -> PaymentRequestDetails {
        fetched.append(url)
        callbackSchemes.append(callbackScheme)
        if holds { await withCheckedContinuation { held = $0 } }
        if Task.isCancelled {
            cancelledFetches += 1
            throw CancellationError()
        }
        return try result.get()
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private final class FakeClipboard: ClipboardReading {
    private(set) var readCount = 0
    var hasContent: Bool { false }

    func readString() -> String? {
        readCount += 1
        return nil
    }
}

private final class FakeLookup: IdentityLooking {
    var results: [IdentityLookupResult] = []
    var suspends = false
    private(set) var lookedUp: [String] = []
    private var pending: CheckedContinuation<IdentityLookupResult, Never>?

    func lookup(id: String, network: WalletEnvironment.NetworkKind) async -> IdentityLookupResult {
        lookedUp.append(id)
        if suspends { return await withCheckedContinuation { pending = $0 } }
        return results.isEmpty ? .couldNotCheck : results.removeFirst()
    }

    func resume(_ result: IdentityLookupResult) {
        pending?.resume(returning: result)
        pending = nil
    }
}

private final class FakeBalances: ExternalSendBalanceReading {
    let values: [SendSource: UInt64]
    /// Shielded and Identity Shielded, read as the live reader reads them (a hold included); nil: from `values`.
    let states: ShieldedSourceStates?
    /// When set, the next read suspends until `release`.
    var holds = false
    private(set) var reads = 0
    private var held: CheckedContinuation<Void, Never>?

    init(values: [SendSource: UInt64], states: ShieldedSourceStates? = nil) {
        self.values = values
        self.states = states
    }

    var isHolding: Bool { held != nil }

    func sourceBalance(of source: SendSource) async -> SourceBalanceRead {
        reads += 1
        if holds {
            holds = false
            await withCheckedContinuation { held = $0 }
        }
        if let states, let read = await states.read(source) { return read }
        return values[source].map { .known($0) } ?? .unknown
    }

    /// As the live reader: a held source has no spendable balance (one read, through `sourceBalance`).
    func spendableBalance(of source: SendSource) async -> UInt64? {
        await sourceBalance(of: source).known
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private final class FakeCurrentIdentity: CurrentIdentityReading {
    /// When set, the next read suspends until `release`.
    var holds = false
    private(set) var reads = 0
    private var held: CheckedContinuation<Void, Never>?

    var isHolding: Bool { held != nil }

    func currentIdentity() async -> SelectSourceIdentity? {
        reads += 1
        if holds {
            holds = false
            await withCheckedContinuation { held = $0 }
        }
        return nil
    }

    func release() {
        held?.resume()
        held = nil
    }
}

@MainActor
private final class FakeEstimator: SendFeeEstimating {
    private(set) var calls = 0

    func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate {
        calls += 1
        return .fee(1_000)
    }
}

/// A sweep planner whose plan a test changes between Max taps.
private final class FakeSweepPlanner: SendMaxPlanning {
    var plan: SendMaxPlan?

    init(_ plan: SendMaxPlan?) {
        self.plan = plan
    }

    func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
        plan.map { .planned($0) } ?? .unavailable(reason: nil)
    }
    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
        -> SendFundingCheck { .notChecked }
    func fundingLimit(route: SendRoute) async -> SendFundingLimit { .none }
}

/// Feature 1 with no answer, and a paying account whose rest is not read.
@MainActor
private final class FakeContactPlanChecks: ContactSourcePlanChecking {
    func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? { nil }
    func spendableCredits(route: SendRoute) async -> UInt64? { nil }
    func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }
}

private struct FakeMaxPlanner: SendMaxPlanning {
    func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
        .unavailable(reason: nil)
    }
    /// Every amount fits; Platform to Core answers with the SDK's acceptance, as the live planner does.
    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
        -> SendFundingCheck {
        route.isDecidedBySDKPreflight ? .withdrawal(.answer(amount * 1000, canWithdraw: true)) : .notChecked
    }
    func fundingLimit(route: SendRoute) async -> SendFundingLimit { .none }
}

private struct FakeConverter: SendAmountConverting {
    func fiat(forDuffs duffs: UInt64) -> Decimal? { nil }
    func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
    func fiatText(forDuffs duffs: UInt64) -> String? { nil }
    func fiatText(forCredits credits: UInt64) -> String? { nil }
}

/// The executor at its protocol. A Core to Core prepare carries a standard plan with `coreTxHash`, as the live one
/// does, so the flow can read the txid the success screen needs.
@MainActor
private final class FakeLockResumer: HeldAssetLockResuming {
    private(set) var resumed: [HeldAssetLock] = []
    /// Runs inside `resume`, before it answers.
    var onResume: (() async -> Void)?
    /// Thrown by `resume` once `onResume` ran; nil answers completed.
    var failure: Error?

    func resume(_ lock: HeldAssetLock) async throws -> AssetLockRecoveryService.Outcome {
        resumed.append(lock)
        await onResume?()
        if let failure { throw failure }
        return .completed
    }
}

/// Confirm's Send prompt, passed: the real executor asks it before every send (ADR-0093).
@MainActor
private final class AllowingPrompt: SendAuthenticationPrompting {
    var didAuthenticate: Bool { false }
    func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome {
        .authenticated(usedBiometrics: false)
    }
}

@MainActor
private final class FakeExecutor: ExternalSendExecuting {
    var prepareResults: [Result<UInt64, ExternalSendError>] = []
    var sendOutcome: SendOutcome = .sent
    var coreTxHash = Data(repeating: 7, count: 32)
    /// False: a Core to Core prepare carries no txid, as a routed plan does.
    var coreHasTxid = true
    private(set) var preparedDestinations: [Destination] = []
    /// Each prepare's Max and the sweep credits it carried.
    private(set) var preparedMax: [(isMax: Bool, sweepCredits: UInt64?)] = []
    /// Runs when `prepare` is called, before it answers.
    var onPrepare: (() -> Void)?
    /// When set, the next prepare refuses the contact payment with it.
    var contactRefusal: ContactPrepareRefusal?

    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> PreparedExternalSend {
        preparedDestinations.append(destination)
        preparedMax.append((isMax, sweepCredits))
        onPrepare?()
        if let refusal = contactRefusal {
            contactRefusal = nil
            throw refusal
        }
        let fee: UInt64
        if prepareResults.isEmpty {
            fee = 226
        } else {
            switch prepareResults.removeFirst() {
            case .success(let value): fee = value
            case .failure(let error): throw error
            }
        }
        guard route == .coreToCore, coreHasTxid else {
            return PreparedExternalSend(
                route: route, amount: amount, fee: fee, isMax: isMax, plan: .routed(destination: destination))
        }
        let standard = PreparedStandardSend(
            txData: Data([0x01]), txHash: coreTxHash, fee: fee, address: destination.text, amount: amount,
            ensureOnlineAction: {}, broadcastAction: { .accepted(txid: "") })
        return PreparedExternalSend(route: route, amount: amount, fee: fee, isMax: isMax, plan: .standard(standard))
    }

    /// Runs while the send is running, before it answers.
    var onSend: (() -> Void)?

    /// When set, a send suspends until `releaseSend`.
    var holdsSend = false
    private var heldSend: CheckedContinuation<Void, Never>?
    var isHoldingSend: Bool { heldSend != nil }

    func releaseSend() {
        holdsSend = false
        heldSend?.resume()
        heldSend = nil
    }

    /// When set, a send reports that it waits on the network before it answers.
    var reportsSlowNetwork = false

    /// What `authorize` answers, one per call; none left authorizes (or, with `authorizes` off, a refused prompt).
    /// When `holdsAuthorize` is set it suspends at the prompt until `releaseAuthorize`.
    var authorizeResults: [ConfirmAuthorization] = []
    var authorizes = true
    var holdsAuthorize = false
    private var heldAuthorize: CheckedContinuation<Void, Never>?
    var isHoldingAuthorize: Bool { heldAuthorize != nil }
    private(set) var authorizations = 0
    private(set) var sends = 0
    var sendCount: Int { sends }

    func releaseAuthorize() {
        holdsAuthorize = false
        heldAuthorize?.resume()
        heldAuthorize = nil
    }

    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization {
        authorizations += 1
        let result = authorizeResults.isEmpty
            ? (authorizes ? ConfirmAuthorization.authorized : .promptRefused) : authorizeResults.removeFirst()
        guard case .authorized = result else { return result }
        promptOpens()
        if holdsAuthorize { await withCheckedContinuation { heldAuthorize = $0 } }
        return authorizes ? result : .promptRefused
    }

    func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
        sends += 1
        onSend?()
        if reportsSlowNetwork { prepared.onSlowNetwork?() }
        if holdsSend { await withCheckedContinuation { heldSend = $0 } }
        return sendOutcome
    }

    func discard(_ prepared: PreparedExternalSend) {}
}

/// The standard send edge of the real executor: hands out a prepared transaction whose broadcast is accepted.
private final class FakeStandardSend: CoreStandardSending {
    private(set) var broadcasts = 0

    func prepareStandardSend(address: String, amount: UInt64) async throws -> PreparedStandardSend {
        PreparedStandardSend(
            txData: Data([0x01]), txHash: Data(repeating: 0xe9, count: 32), fee: 226, address: address, amount: amount,
            ensureOnlineAction: {},
            broadcastAction: { [unowned self] in
                broadcasts += 1
                return .accepted(txid: "")
            })
    }
}

/// The BIP70 send edge of the real executor: records the request it is given to build and, once sent, hands back
/// the merchant's callback URL.
@MainActor
private final class FakePaymentRequestSend: CorePaymentRequestSending {
    var callbackURL: URL?
    var sendError: Error?
    private(set) var prepared: [BIP70ConfirmationBox] = []
    private(set) var sentCount = 0

    /// When set, the next prepare suspends until `resumePrepare`.
    var holdsNextPrepare = false
    /// How many prepared sends gave the request's claim back.
    private(set) var releases = 0
    private var heldPrepare: CheckedContinuation<Void, Never>?
    private var heldFailure: Error?

    var isHoldingPrepare: Bool { heldPrepare != nil }

    /// The txid of the `index`-th prepare (from 1), so two prepared sends can be told apart.
    static func txidWire(ofPrepare index: Int) -> Data {
        Data(repeating: 0xb1 + UInt8(index), count: 32)
    }

    /// Lets the held prepare go on, or fail with `error`.
    func resumePrepare(failing error: Error? = nil) {
        heldFailure = error
        heldPrepare?.resume()
        heldPrepare = nil
    }

    /// Thrown by the next prepare, before the request is claimed (as a refusal before the PIN gives it back).
    var prepareError: Error?

    func preparePaymentRequestSend(_ request: BIP70ConfirmationBox) async throws -> PreparedPaymentRequestSend {
        prepared.append(request)
        if let prepareError {
            self.prepareError = nil
            throw prepareError
        }
        let txidWire = Self.txidWire(ofPrepare: prepared.count)
        if holdsNextPrepare {
            holdsNextPrepare = false
            await withCheckedContinuation { heldPrepare = $0 }
            if let heldFailure {
                self.heldFailure = nil
                throw heldFailure
            }
        }
        // The request's single-use claim, as the live send takes it: held from the build, given back by `release`,
        // and kept once the send ran. Two preparations of one request may overlap here (the live one refuses the
        // second): only the one that took the claim gives it back.
        let claim = request.confirmation.sendGuard
        let ownsClaim = (try? claim.begin()) != nil
        let txidDisplay = Data(txidWire.reversed())
        return PreparedPaymentRequestSend(
            txidWire: txidWire, fee: 226,
            sendAction: { [unowned self] in
                sentCount += 1
                if let sendError { throw sendError }
                return SendResult(
                    txidHexDisplay: String(repeating: "b2", count: 32), txHashDisplay: txidDisplay, fee: 226,
                    amount: request.amount, primaryAddress: nil, ackMemo: nil, callbackURL: callbackURL)
            },
            release: { [unowned self] in
                releases += 1
                if ownsClaim { claim.reset() }
            })
    }
}

/// The outcome of a send whose screen closed waits for the unlocked app of the same wallet, and shows once.
@MainActor
final class DetachedSendOutcomesTests: XCTestCase {
    private var unlocked = false
    private var generation: UInt64 = 7
    private var shown: [String?] = []
    private let presenter = UIViewController()
    private var saved: (() -> Bool, () -> UIViewController?, () -> UInt64, (DetachedSendOutcomes.Notice, UIViewController) -> Void)?

    /// A center of the tests' own: the host app's real root posts the same names on a real activation.
    private let center = NotificationCenter()
    private var savedCenter: NotificationCenter?

    override func setUp() async throws {
        saved = (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter,
                 DetachedSendOutcomes.currentWalletGeneration, DetachedSendOutcomes.show)
        DetachedSendOutcomes.resetForTests()
        savedCenter = DetachedSendOutcomes.center
        DetachedSendOutcomes.center = center
        DetachedSendOutcomes.canShow = { [unowned self] in unlocked }
        DetachedSendOutcomes.presenter = { [unowned self] in presenter }
        DetachedSendOutcomes.currentWalletGeneration = { [unowned self] in generation }
        DetachedSendOutcomes.show = { [unowned self] notice, _ in shown.append(notice.text) }
    }

    override func tearDown() async throws {
        DetachedSendOutcomes.resetForTests()
        if let savedCenter { DetachedSendOutcomes.center = savedCenter }
        if let saved {
            DetachedSendOutcomes.canShow = saved.0
            DetachedSendOutcomes.presenter = saved.1
            DetachedSendOutcomes.currentWalletGeneration = saved.2
            DetachedSendOutcomes.show = saved.3
        }
    }

    private func notice(_ text: String, generation: UInt64 = 7) -> DetachedSendOutcomes.Notice {
        .init(style: .success, text: text, callbackURL: nil, walletGeneration: generation)
    }

    /// didBecomeActive alone delivers nothing, whatever the lock flag reads then: it can still be the previous
    /// activation's, before the root decided whether the session expired. The root's decision delivers.
    func testAnActivationDeliversOnlyOnceTheRootDecidedTheLock() {
        DetachedSendOutcomes.post(notice("Sent"))
        XCTAssertTrue(shown.isEmpty)

        unlocked = true // the flag the previous activation left, read before the root's observer ran
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(shown.isEmpty, "not on raw activation")

        center.post(name: Notification.Name("DWAppDidCheckLockOnActivationNotification"), object: nil)
        XCTAssertEqual(shown, ["Sent"])
    }

    /// The root decided the lock comes up: its decision delivers nothing, the unlock does.
    func testAnActivationThatLocksWaitsForTheUnlock() {
        DetachedSendOutcomes.post(notice("Sent"))
        center.post(name: Notification.Name("DWAppDidCheckLockOnActivationNotification"), object: nil)
        XCTAssertTrue(shown.isEmpty)
        unlocked = true
        center.post(name: Notification.Name("DWAppDidUnlockNotification"), object: nil)
        XCTAssertEqual(shown, ["Sent"])
    }

    func testNothingShowsWhileLockedAndItShowsOnceAfterTheUnlock() {
        DetachedSendOutcomes.post(notice("Sent"))
        XCTAssertTrue(shown.isEmpty, "not on the lock screen")
        XCTAssertEqual(DetachedSendOutcomes.pending.count, 1)

        unlocked = true
        center.post(name: Notification.Name("DWAppDidUnlockNotification"), object: nil)
        XCTAssertEqual(shown, ["Sent"])
        DetachedSendOutcomes.deliver()
        XCTAssertEqual(shown, ["Sent"], "shown once")
    }

    func testAnOutcomeFromAnotherWalletIsDiscarded() {
        DetachedSendOutcomes.post(notice("Sent"))
        generation = 8
        unlocked = true
        DetachedSendOutcomes.deliver()
        XCTAssertTrue(shown.isEmpty)
        XCTAssertTrue(DetachedSendOutcomes.pending.isEmpty)
    }

    func testWithNoPresenterTheOutcomeWaits() {
        unlocked = true
        DetachedSendOutcomes.presenter = { nil }
        DetachedSendOutcomes.post(notice("Sent"))
        XCTAssertTrue(shown.isEmpty)
        XCTAssertEqual(DetachedSendOutcomes.pending.count, 1, "kept, not lost")
    }

    /// A send's details screen is not opened over whatever is on screen once its host is gone: the Sent Toast says it
    /// went, as for a Core send's transaction screen.
    func testASendDetailsSuccessAfterLeavingIsTheSentToast() {
        let details = SendSuccessDetails(
            amountDuffs: 1, isAmountEstimate: false, amountAccessibilityText: "", fiatText: nil, fromText: "",
            toText: "", feeText: nil, feeAccessibilityText: "", date: Date(timeIntervalSince1970: 0), dateText: "")
        ExternalSendHostController.reportAfterLeaving(
            .success(.sendDetails(details), txidWire: nil, callbackURL: nil), walletGeneration: 7)
        XCTAssertEqual(DetachedSendOutcomes.pending.first?.text, "Sent")
        XCTAssertEqual(DetachedSendOutcomes.pending.count, 1)
    }

    /// A failure after the screen closed says why, not only that nothing was sent.
    func testTheFailureToastSaysWhy() {
        let content = SendFailedContent(title: "Send failed", reason: "You are offline.",
                                        info: "Nothing was sent. Your money is still in your Core balance.")
        ExternalSendHostController.reportAfterLeaving(.failedAfterLeaving(content), walletGeneration: 7)
        XCTAssertEqual(DetachedSendOutcomes.pending.first?.text,
                       "Send failed. You are offline. Nothing was sent. Your money is still in your Core balance.")
    }

    /// An inactive app (on the way back the lock comes up only at didBecomeActive) holds an on-screen outcome too.
    func testAnInactiveAppHoldsAnOnScreenOutcome() throws {
        let realCanShow = try XCTUnwrap(saved).0
        let savedIsLocked = DetachedSendOutcomes.isLocked
        let savedIsAppActive = DetachedSendOutcomes.isAppActive
        defer {
            DetachedSendOutcomes.isLocked = savedIsLocked
            DetachedSendOutcomes.isAppActive = savedIsAppActive
        }
        DetachedSendOutcomes.canShow = realCanShow
        DetachedSendOutcomes.isLocked = { false }
        DetachedSendOutcomes.isAppActive = { false }
        XCTAssertTrue(DetachedSendOutcomes.mustWait(), "unlocked but inactive waits")
        DetachedSendOutcomes.isAppActive = { true }
        XCTAssertFalse(DetachedSendOutcomes.mustWait())
        DetachedSendOutcomes.isLocked = { true }
        XCTAssertTrue(DetachedSendOutcomes.mustWait(), "locked waits")
    }

    /// Between resigning active and the root's lock decision for the next activation, the lock state is unknown, so
    /// nothing shows even when the last decision was "unlocked" and the app reads active again.
    func testNothingShowsWhileTheNextLockDecisionIsPending() throws {
        let realCanShow = try XCTUnwrap(saved).0
        let savedIsAppActive = DetachedSendOutcomes.isAppActive
        let overlay = WalletLifecycleOverlayPresenter.shared
        let wasLocked = overlay.lockScreenVisible
        let wasPending = overlay.lockDecisionPending
        let savedIsApplicationActive = overlay.isApplicationActive
        defer {
            DetachedSendOutcomes.isAppActive = savedIsAppActive
            overlay.isApplicationActive = { true }
            overlay.setLockScreenVisible(wasLocked)
            if wasPending { overlay.markLockDecisionPending() }
            overlay.isApplicationActive = savedIsApplicationActive
        }
        DetachedSendOutcomes.canShow = realCanShow
        DetachedSendOutcomes.isAppActive = { true }
        overlay.isApplicationActive = { true }
        overlay.setLockScreenVisible(false)
        XCTAssertFalse(DetachedSendOutcomes.mustWait())

        overlay.markLockDecisionPending()
        XCTAssertTrue(DetachedSendOutcomes.mustWait(), "the previous activation's answer no longer holds")

        // An unlock animation that ends after the app resigned is not the next activation's decision.
        overlay.isApplicationActive = { false }
        overlay.setLockScreenVisible(false)
        XCTAssertTrue(overlay.lockDecisionPending)
        XCTAssertTrue(DetachedSendOutcomes.mustWait(), "still pending")

        overlay.isApplicationActive = { true }
        overlay.setLockScreenVisible(false)
        XCTAssertFalse(DetachedSendOutcomes.mustWait(), "the root decided while active: unlocked")
    }

    func testInTheUnlockedAppItShowsAtOnce() {
        unlocked = true
        DetachedSendOutcomes.post(notice("Send in progress"))
        XCTAssertEqual(shown, ["Send in progress"])
    }

    /// A send's "in progress" Toast that waits in the queue is not shown once the send's outcome overtook it: the
    /// outcome shows alone at the unlock. Without the outcome, the waiting Toast shows.
    func testAQueuedInProgressToastIsDroppedOnceTheOutcomeOvertookIt() {
        let content = SendFailedContent(title: "Send failed", reason: "You are offline.", info: "Nothing was sent.")
        let superseded = ExternalSendHostController.ProgressNotice()
        ExternalSendHostController.reportAfterLeaving(
            .toast(title: "Send in progress", message: "Wait."), walletGeneration: 7, progressNotice: superseded)
        superseded.supersede()
        ExternalSendHostController.reportAfterLeaving(.failedAfterLeaving(content), walletGeneration: 7)

        let waiting = ExternalSendHostController.ProgressNotice()
        ExternalSendHostController.reportAfterLeaving(
            .toast(title: "Still sending", message: "Wait."), walletGeneration: 7, progressNotice: waiting)

        unlocked = true
        center.post(name: Notification.Name("DWAppDidUnlockNotification"), object: nil)

        XCTAssertEqual(shown.count, 2)
        XCTAssertFalse(shown.contains { $0?.hasPrefix("Send in progress") == true }, "the overtaken in-progress Toast is dropped")
        XCTAssertTrue(shown.first??.hasPrefix("Send failed") == true)
        XCTAssertTrue(shown.last??.hasPrefix("Still sending") == true, "an in-progress Toast nothing overtook still shows")
    }

    /// The app's own `show` puts every notice on screen, whether or not it carries an in-progress mark.
    func testTheDefaultShowPresentsEveryNotice() throws {
        let show = try XCTUnwrap(saved?.3)
        let owner = UIViewController()
        _ = owner.view
        show(notice("Sent"), owner)
        XCTAssertEqual(owner.children.count, 1, "a notice without an in-progress mark shows")

        var progress = notice("Send in progress")
        progress.progress = ExternalSendHostController.ProgressNotice()
        show(progress, owner)
        XCTAssertEqual(owner.children.count, 2)
        XCTAssertNotNil(progress.progress?.shownToast, "the in-progress Toast is kept to take off later")
    }

    /// The outcome takes an in-progress Toast that already shows off the screen, so the two never stack.
    func testTheOutcomeTakesAShownInProgressToastOffTheScreen() {
        let owner = UIViewController()
        _ = owner.view
        let progress = ExternalSendHostController.ProgressNotice()
        progress.shownToast = owner.presentDashUIKitToast(style: .info, message: "Send in progress")
        XCTAssertEqual(owner.children.count, 1)

        progress.supersede()

        XCTAssertTrue(owner.children.isEmpty)
        XCTAssertTrue(owner.view.subviews.isEmpty)
    }
}

private final class AnchorProvider: PaymentControllerPresentationContextProviding {
    let anchor = UIViewController()
    func presentationAnchorForPaymentController(_ controller: PaymentController) -> PaymentControllerPresentationAnchor {
        anchor
    }
}
