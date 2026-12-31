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
@testable import dashpay
import XCTest

/// The Confirm sheet's ViewModel (SCR-06, SCR-08; AC-01, AC-01b, AC-09, AC-12, AC-12b, AC-16, AC-17, AC-18):
/// only the edges are faked (the executor at `ExternalSendExecuting` and the balances); the pair policy, the amount
/// rules and the ViewModel are the real ones.
@MainActor
final class ConfirmViewModelTests: XCTestCase {
    private typealias State = ConfirmViewModel.State

    // MARK: - Fixtures

    private let oneDash: UInt64 = 100_000_000
    private let fee: UInt64 = 1_000
    private let coreBalance: UInt64 = 500_000_000
    private let platformBalance: UInt64 = 200_000_000
    private let shieldedBalance: UInt64 = 300_000_000
    private let ownID = "OwnIdentityIDxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    private let coreDestination = Destination(type: .coreAddress, text: "XyCoreAddressAbcdefghijklmnopqrstuv")
    private let shieldedDestination = Destination(type: .shieldedAddress, text: "dash1shieldedaddressabcdefghijklmn")
    private var executor = FakeExecutor()
    private var backToSend: [ConfirmViewModel.BackToSend] = []
    private var outcomes: [SendOutcome] = []

    override func setUp() {
        super.setUp()
        resetFakes()
    }

    private func resetFakes() {
        executor = FakeExecutor()
        backToSend = []
        outcomes = []
    }

    /// Confirm names the identity and History's row records its owner from one read, Send's: the Current identity is
    /// "Your identity" and the wallet's own (with the wallet it was read for); any other identity is named by its
    /// username and someone else's; an own identity read without a wallet is left to the ledger.
    func testConfirmsNameAndTheRowsOwnerAgree() async {
        let walletId = Data(repeating: 9, count: 32)
        let own = IdentityRecipient(id: "OwnIdentityA", username: "alice", isOwnCurrentIdentity: true)
        let other = IdentityRecipient(id: "OtherIdentityB", username: "bob", isOwnCurrentIdentity: false)
        let cases: [(IdentityRecipient, Data?, String, CreditSendDestinationOwner)] = [
            (own, walletId, String(localized: "Your identity", comment: ""), .spendingWallet(walletId)),
            (other, walletId, "bob", .someoneElse),
            (own, nil, String(localized: "Your identity", comment: ""), .unknownToSite),
        ]
        for (route, (recipient, wallet, name, owner)) in zip([SendRoute.platformToIdentity, .identityToIdentity,
                                                              .platformToIdentity], cases) {
            executor = FakeExecutor()
            executor.prepareResults = [.success(fee)]
            let vm = makeVM(route: route, recipient: recipient, ownIdentityWalletId: wallet)
            await vm.start()
            XCTAssertTrue(vm.toAccessibilityValue.hasPrefix(name + " · "), vm.toAccessibilityValue)
            XCTAssertEqual(executor.owners, [owner], "\(name)")
        }
        let address = SendAmountRequest(route: .platformToPlatform, destination: Destination(
            type: .platformAddress, text: "x"), amount: 1, isMax: false, isOwnIdentityDestination: false)
        XCTAssertEqual(address.destinationOwner, .unknownToSite, "addresses are left to the ledger")
    }

    private func makeVM(
        route: SendRoute, destination: Destination? = nil, amount: UInt64? = nil, isMax: Bool = false,
        sweepCredits: UInt64? = nil, recipient: IdentityRecipient? = nil, identityCredits: UInt64 = 500_000_000_000,
        converter: SendAmountConverting = FakeConverter(rate: 25), balances: ExternalSendBalanceReading? = nil,
        isOwnIdentityDestination: Bool? = nil, ownIdentityWalletId: Data? = nil
    ) -> ConfirmViewModel {
        let target = destination ?? defaultDestination(for: route)
        let balances = balances ?? FakeBalances(values: [
            .core: coreBalance, .shielded: shieldedBalance, .platform: platformBalance, .identity: identityCredits])
        let request = SendAmountRequest(route: route, destination: target, amount: amount ?? oneDash, isMax: isMax,
                                        sweepCredits: sweepCredits,
                                        isOwnIdentityDestination: isOwnIdentityDestination
                                            ?? (recipient?.isOwnCurrentIdentity == true),
                                        ownIdentityWalletId: ownIdentityWalletId)
        let vm = ConfirmViewModel(
            request: request, recipient: recipient, executor: executor, balances: balances, converter: converter)
        vm.onBackToSend = { [unowned self] reason in backToSend.append(reason) }
        vm.onOutcome = { [unowned self] outcome in outcomes.append(outcome) }
        return vm
    }

    private func defaultDestination(for route: SendRoute) -> Destination {
        switch route {
        case .coreToShielded, .shieldedToShielded, .platformToShielded, .shieldedToContact, .identityShieldedToContact:
            return shieldedDestination
        case .coreToIdentity, .shieldedToIdentity, .platformToIdentity, .identityToIdentity:
            return Destination(type: .identityID, text: "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn")
        case .coreToPlatform, .shieldedToPlatform, .platformToPlatform, .identityToPlatform:
            return Destination(type: .platformAddress, text: "dash1platformaddressabcdefghijklmnop")
        case .coreToCore, .shieldedToCore, .platformToCore, .identityToCore:
            return coreDestination
        }
    }

    private func readyVM(
        route: SendRoute, destination: Destination? = nil, amount: UInt64? = nil, isMax: Bool = false,
        recipient: IdentityRecipient? = nil, identityCredits: UInt64 = 500_000_000_000, feeToUse: UInt64? = nil,
        isOwnIdentityDestination: Bool? = nil
    ) async -> ConfirmViewModel {
        executor.prepareResults = [.success(feeToUse ?? fee)]
        let vm = makeVM(route: route, destination: destination, amount: amount, isMax: isMax, recipient: recipient,
                        identityCredits: identityCredits, isOwnIdentityDestination: isOwnIdentityDestination)
        await vm.start()
        XCTAssertEqual(vm.state, .ready)
        return vm
    }

    // MARK: - Preparing (AC-01)

    func testStartPreparesTheExactSendWhileShowingPreparing() async {
        executor.prepareResults = [.success(fee)]
        let vm = makeVM(route: .coreToCore, amount: 2 * oneDash, isMax: true)
        XCTAssertEqual(vm.state, .preparing)
        XCTAssertNil(vm.feeText)
        XCTAssertNil(vm.totalText)
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertEqual(executor.sentCalls, 0)
        await vm.start()
        XCTAssertEqual(executor.prepareCalls.count, 1)
        XCTAssertEqual(executor.prepareCalls.first?.route, .coreToCore)
        XCTAssertEqual(executor.prepareCalls.first?.destination, coreDestination)
        XCTAssertEqual(executor.prepareCalls.first?.amount, 2 * oneDash)
        XCTAssertEqual(executor.prepareCalls.first?.isMax, true)
        XCTAssertEqual(executor.sentCalls, 0, "nothing is broadcast before the Confirm tap")
    }

    func testAShieldedMaxPreparesWithThePlansExactCredits() async {
        executor.prepareResults = [.success(fee)]
        let vm = makeVM(route: .shieldedToPlatform, amount: 123_456, isMax: true, sweepCredits: 123_456_789)
        await vm.start()
        XCTAssertEqual(executor.prepareCalls.first?.amount, 123_456)
        XCTAssertEqual(executor.prepareCalls.first?.sweepCredits, 123_456_789)
    }

    // MARK: - Units and fiat

    func testIdentityPrepareGetsCreditsAndOtherSourcesGetDuffs() async {
        _ = await readyVM(route: .identityToCore, amount: 2 * oneDash)
        XCTAssertEqual(executor.prepareCalls.last?.amount, 2 * oneDash * 1000)
        for route in [SendRoute.coreToCore, .shieldedToCore, .platformToCore] {
            _ = await readyVM(route: route, amount: 2 * oneDash)
            XCTAssertEqual(executor.prepareCalls.last?.amount, 2 * oneDash, "\(route)")
        }
    }

    func testAmountShowsItsLocalValueWhenThereIsARate() async {
        let vm = await readyVM(route: .coreToCore, amount: 2 * oneDash)
        XCTAssertEqual(vm.amountFiatText, "$50")
    }

    func testAmountFiatIsNilWithoutARate() async {
        executor.prepareResults = [.success(fee)]
        let vm = makeVM(route: .coreToCore, converter: FakeConverter(rate: nil))
        await vm.start()
        XCTAssertNil(vm.amountFiatText)
    }

    // MARK: - Ready: amount, binding fee, total, From, To (AC-01)

    func testReadyShowsAmountBindingFeeTotalFromAndTo() async {
        let vm = await readyVM(route: .coreToCore, amount: 2 * oneDash)
        XCTAssertEqual(vm.amountText, (2 * oneDash).formattedDashAmount)
        XCTAssertEqual(vm.feeText, fee.formattedDashAmount)
        XCTAssertEqual(vm.totalText, (2 * oneDash + fee).formattedDashAmount)
        XCTAssertEqual(vm.fromText, "Core")
        XCTAssertTrue(vm.toText.hasPrefix(String(coreDestination.text.prefix(6))), vm.toText)
        XCTAssertTrue(vm.toText.contains("…"), vm.toText)
        XCTAssertTrue(vm.isConfirmEnabled)
        XCTAssertTrue(backToSend.isEmpty)
    }

    func testIdentityFeeInCreditsIsShownAndTotalledInDash() async {
        let feeCredits: UInt64 = 2_000_000
        let vm = await readyVM(route: .identityToCore, feeToUse: feeCredits)
        let feeDuffs = AmountRules.dashValue(of: feeCredits)
        XCTAssertEqual(vm.fromText, "Identity")
        XCTAssertEqual(vm.feeText, "~ " + feeDuffs.formattedDashAmount)
        XCTAssertEqual(vm.totalText, "~ " + (oneDash + feeDuffs).formattedDashAmount)
    }

    // MARK: - Exact or estimated fee (ADR-0043)

    private let estimateRoutes: [SendRoute] = [
        .coreToShielded, .coreToIdentity, .coreToPlatform,
        .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
        .identityToCore, .identityToPlatform, .identityToIdentity
    ]

    func testCoreToCoreFeeIsExactWithoutTildeOrNote() async {
        let vm = await readyVM(route: .coreToCore, amount: 2 * oneDash)
        XCTAssertTrue(vm.isFeeExact)
        XCTAssertEqual(vm.feeText, fee.formattedDashAmount)
        XCTAssertEqual(vm.totalText, (2 * oneDash + fee).formattedDashAmount)
        XCTAssertEqual(vm.feeAccessibilityValue, fee.formattedDashAmount)
    }

    func testPaymentRequestFeeIsExact() async {
        let request = Destination(type: .paymentRequest, text: "",
                                  paymentRequestURL: URL(string: "https://merchant.example/r/1"))
        let vm = await readyVM(route: .coreToCore, destination: request)
        XCTAssertTrue(vm.isFeeExact)
        XCTAssertFalse(vm.feeText?.hasPrefix("~") ?? true, vm.feeText ?? "nil")
        XCTAssertFalse(vm.totalText?.hasPrefix("~") ?? true, vm.totalText ?? "nil")
    }

    func testEveryOtherRouteShowsTheFeeAndTotalAsAnEstimate() async {
        for route in estimateRoutes {
            let vm = await readyVM(route: route, amount: oneDash)
            let feeDuffs = route.source == .identity ? AmountRules.dashValue(of: fee) : fee
            XCTAssertFalse(vm.isFeeExact, "\(route)")
            XCTAssertEqual(vm.feeText, "~ " + feeDuffs.formattedDashAmount, "\(route)")
            XCTAssertEqual(vm.totalText, "~ " + (oneDash + feeDuffs).formattedDashAmount, "\(route)")
            XCTAssertEqual(vm.feeAccessibilityValue, "about " + feeDuffs.formattedDashAmount, "\(route)")
            XCTAssertEqual(vm.totalAccessibilityValue, "about " + (oneDash + feeDuffs).formattedDashAmount,
                           "\(route)")
        }
    }

    func testAnEstimateRouteShowsNoTildeOrNoteWhilePreparing() {
        let vm = makeVM(route: .platformToCore)
        XCTAssertNil(vm.feeText)
    }

    /// Closed while the warnings read the identity balance: the prepared send is released and Confirm never turns ready.
    func testClosingWhileTheWarningsAreReadNeverTurnsReady() async {
        executor.prepareResults = [.success(fee)]
        let balances = HeldIdentityBalance()
        let vm = makeVM(route: .identityToCore, balances: balances)
        let starting = Task { await vm.start() }
        for _ in 0 ..< 200 where !balances.isHolding {
            await Task.yield()
        }
        XCTAssertTrue(balances.isHolding, "the warnings never read the identity balance")

        vm.cancel()
        balances.release()
        await starting.value

        XCTAssertEqual(vm.state, .preparing)
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertEqual(executor.discarded, 1)
    }

    // MARK: - The PIN on Send (ADR-0093), balance not enough

    func testStartDoesNotPromptAndSendPromptsBeforeItSends() async {
        let vm = await readyVM(route: .coreToCore)
        XCTAssertEqual(executor.events, [], "Confirm opens without a prompt")

        await vm.confirm()

        XCTAssertEqual(executor.events, [.authorize, .send], "the prompt comes before the send")
        XCTAssertEqual(outcomes.count, 1)
    }

    /// ADR-0093: a cancelled or failed prompt sends nothing, releases the prepared send and goes back to Send.
    func testARefusedPromptReleasesThePreparedSendAndGoesBackToSend() async {
        let vm = await readyVM(route: .platformToCore)
        executor.authorizeResults = [.promptRefused]

        await vm.confirm()

        XCTAssertEqual(executor.events, [.authorize])
        XCTAssertEqual(executor.discarded, 1, "the prepared send is released")
        XCTAssertEqual(backToSend, [.cancelled])
        XCTAssertTrue(outcomes.isEmpty, "a refused prompt is not an outcome")

        await vm.confirm()
        XCTAssertEqual(executor.events, [.authorize], "nothing is sent from the closed sheet")
    }

    func testSendIsOffWhileThePromptIsUp() async {
        let vm = await readyVM(route: .coreToCore)
        executor.holdAuthorize = true

        let first = Task { await vm.confirm() }
        while vm.state != .authorizing { await Task.yield() }
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertTrue(vm.isCancelVisible, "Cancel stays while the prompt is up")
        XCTAssertFalse(vm.isDismissLocked)
        await vm.confirm()
        XCTAssertEqual(executor.events, [.authorize], "a second tap while the prompt is up asks nothing")

        executor.releaseAuthorize()
        await first.value
        XCTAssertEqual(executor.events, [.authorize, .send])
    }

    /// While Send's checks run (before the prompt): Send busy and off, no Cancel, no swipe, Cancel and a second tap do
    /// nothing; then the prompt opens and the send goes on.
    func testWhileSendsChecksRunConfirmIsInProgress() async {
        let vm = await readyVM(route: .platformToCore)
        executor.holdChecks = true

        let first = Task { await vm.confirm() }
        while !executor.isHoldingChecks { await Task.yield() }
        XCTAssertEqual(vm.state, .checking)
        XCTAssertTrue(vm.isChecking)
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertFalse(vm.isCancelVisible)
        XCTAssertTrue(vm.isDismissLocked)
        vm.cancel()
        await vm.confirm()
        XCTAssertEqual(executor.events, [.authorize], "a second tap while the checks run asks nothing")
        XCTAssertEqual(executor.discarded, 0, "Cancel does nothing while the checks run")
        XCTAssertEqual(backToSend, [])

        executor.releaseChecks()
        await first.value
        XCTAssertEqual(executor.events, [.authorize, .send])
        XCTAssertEqual(outcomes.count, 1)
    }

    /// A refusal the checks found before the prompt is the send's outcome, once; the executor already discarded the
    /// send and wrote its line.
    func testARefusalFoundByTheChecksIsTheOutcomeOnce() async {
        let vm = await readyVM(route: .platformToCore)
        executor.authorizeResults = [.refused(.notSent(.balanceChanged))]

        await vm.confirm()
        await vm.confirm()

        XCTAssertEqual(executor.events, [.authorize])
        guard outcomes.count == 1, case .notSent(.balanceChanged) = outcomes[0] else {
            return XCTFail("expected one balanceChanged outcome, got \(outcomes)")
        }
        XCTAssertEqual(backToSend, [])
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// A Core top-up whose identity's owner no longer verifies at Confirm's Send goes back to Send's identity line
    /// before the PIN, never a Send failed outcome.
    func testAnOwnerThatNoLongerVerifiesGoesBackToSendsIdentityLine() async {
        let vm = await readyVM(route: .coreToIdentity)
        executor.authorizeResults = [.refused(.notSent(.identityUnverified))]
        await vm.confirm()
        XCTAssertEqual(backToSend, [.identityUnverified])
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// The flow closes Confirm while its checks run: the send is discarded, nothing is reported, and an answer that
    /// comes afterwards (abandoned, or a refusal) reports nothing either.
    func testAConfirmClosedWhileItsChecksRunReportsNothing() async {
        for answer in [ConfirmAuthorization.abandoned, .refused(.notSent(.offline)), .authorized] {
            resetFakes()
            let vm = await readyVM(route: .platformToCore)
            executor.holdChecks = true
            executor.authorizeResults = [answer]
            let first = Task { await vm.confirm() }
            while !executor.isHoldingChecks { await Task.yield() }

            vm.close()
            executor.releaseChecks()
            await first.value

            XCTAssertEqual(executor.discarded, 1, "\(answer)")
            XCTAssertTrue(outcomes.isEmpty, "\(answer)")
            XCTAssertEqual(backToSend, [], "\(answer)")
            XCTAssertEqual(executor.sentCalls, 0, "\(answer)")
        }
    }

    /// A Core lock only coins still confirming would fund goes back to Send with how much is confirming, never as the
    /// fee failure; only a fee that cannot be read is that.
    func testACoreLockFundedOnlyOnceFinalGoesBackToSendAsStillConfirming() async {
        for route in [SendRoute.coreToShielded, .coreToIdentity, .coreToPlatform] {
            for isMax in [false, true] where !(isMax && route == .coreToShielded) {
                resetFakes()
                executor.prepareResults = [.failure(.fundsStillConfirming(confirmingDuffs: 7, nothingUsableYet: isMax))]
                await makeVM(route: route, isMax: isMax).start()
                XCTAssertEqual(backToSend, [.fundsStillConfirming(confirmingDuffs: 7, nothingUsableYet: isMax)],
                               "\(route) isMax: \(isMax)")
            }
            resetFakes()
            executor.prepareResults = [.failure(.feeUnavailable)]
            await makeVM(route: route).start()
            XCTAssertEqual(backToSend, [.feeFailed], "\(route)")
        }
    }

    func testAPreparationThatReportsAPromptGoesBackToSendAsCancelled() async {
        for refusal in [ExternalSendError.authenticationCancelled, .authenticationFailed] {
            resetFakes()
            executor.prepareResults = [.failure(refusal)]
            let vm = makeVM(route: .coreToCore)
            await vm.start()
            XCTAssertEqual(backToSend, [.cancelled], "\(refusal)")
            XCTAssertFalse(vm.isConfirmEnabled)
            XCTAssertEqual(executor.events, [])
        }
    }

    /// A Shielded spend runs the SDK plan made at Continue, so the amount, its pool fee and the total are exact. A
    /// withdrawal's Core fee is only the plan's quote: Confirm says what the recipient receives after it, "about".
    func testAShieldedSpendShowsThePlansExactFee() async {
        for route in [SendRoute.shieldedToCore, .shieldedToShielded, .shieldedToPlatform, .shieldedToIdentity] {
            executor = FakeExecutor()
            executor.prepareResults = [.success(fee)]
            let vm = makeVM(route: route)
            await vm.start()
            XCTAssertTrue(vm.isFeeExact, "\(route)")
            XCTAssertEqual(vm.amountDuffs, Int64(oneDash), "\(route)")
            XCTAssertEqual(vm.feeText, fee.formattedDashAmount, "\(route)")
            XCTAssertEqual(vm.totalText, (oneDash + fee).formattedDashAmount, "\(route)")
            // A withdrawal to Core carries its Core fee on top: the recipient receives the amount, with no quote.
            XCTAssertTrue(vm.warnings.allSatisfy { !$0.contains("The recipient receives about") }, "\(route)")
        }
    }

    /// A typed Shielded amount the SDK refuses for a reason of its own (code 79 here) goes back to Send, which marks it
    /// with that reason; nothing is sent.
    func testAShieldedAmountTheSDKRefusesGoesBackToSendWithItsReason() async {
        executor.prepareResults = [.failure(.amountRefused(.outsideWithdrawalRange))]
        let vm = makeVM(route: .shieldedToCore)
        await vm.start()
        XCTAssertEqual(backToSend, [.amountRefused(.outsideWithdrawalRange)])
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// A Core top-up whose identity's owner Continue could not confirm goes back to Send, which says it cannot check
    /// the identity now; nothing is sent and no outcome is written.
    func testACoreTopUpWhoseOwnerIsUnverifiedGoesBackToSend() async {
        executor.prepareResults = [.failure(.identityUnverified)]
        let vm = makeVM(route: .coreToIdentity)
        await vm.start()
        XCTAssertEqual(backToSend, [.identityUnverified])
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// A Shielded plan whose credits duffs round (the fee up, a Max's sweep down) shows its fee and total as an
    /// estimate, visible and spoken; whole-duff credits stay exact.
    func testARoundedShieldedPlanShowsAsAnEstimate() async {
        executor.isRounded = true
        let vm = await readyVM(route: .shieldedToPlatform)
        XCTAssertFalse(vm.isFeeExact)
        XCTAssertEqual(vm.feeText, "~ " + fee.formattedDashAmount)
        XCTAssertEqual(vm.totalText, "~ " + (oneDash + fee).formattedDashAmount)
        XCTAssertEqual(vm.feeAccessibilityValue, "about " + fee.formattedDashAmount)
        XCTAssertFalse(vm.isAmountEstimate)
        XCTAssertNil(vm.amountAccessibilityLabel)
        executor.isAmountRounded = true
        let roundedMax = await readyVM(route: .shieldedToPlatform, isMax: true)
        XCTAssertTrue(roundedMax.isAmountEstimate)
        let fiat = roundedMax.amountFiatText.map { ", " + $0 } ?? ""
        XCTAssertEqual(roundedMax.amountAccessibilityLabel, "about " + oneDash.formattedDashAmount + fiat)
        XCTAssertFalse(fiat.isEmpty, "the fiat value is kept")
        executor.isAmountRounded = false
        executor.isRounded = false
        let exact = await readyVM(route: .shieldedToPlatform)
        XCTAssertTrue(exact.isFeeExact)
        XCTAssertFalse(exact.isAmountEstimate)
    }

    /// Leaving Confirm while it prepares (closed, or another source picked) cancels the preparation, so a plan that
    /// lands afterwards asks for no PIN (the executor checks before its authentication gate).
    func testClosingConfirmWhilePreparingCancelsThePreparation() async {
        executor.holdPrepare = true
        executor.prepareResults = [.success(fee)]
        let vm = makeVM(route: .shieldedToShielded)
        let start = Task { await vm.start() }
        while !executor.isPrepareHeld { await Task.yield() }
        vm.cancel()
        executor.releasePrepare()
        await start.value
        XCTAssertEqual(executor.sawPrepareCancelled, true)
        XCTAssertEqual(backToSend, [.cancelled])
    }

    /// A Shielded Max whose plan no longer holds at send is a Max not confirmed: Send failed says so (the flow plans
    /// the Max again behind it), as for every Max.
    func testAShieldedMaxWhosePlanChangedAtSendIsSendFailed() async {
        let vm = await readyVM(route: .shieldedToShielded, isMax: true)
        executor.sendOutcome = .notSent(.balanceChanged)
        await vm.confirm()
        XCTAssertEqual(outcomes.map(\.logName), [SendOutcome.notSent(.balanceChanged).logName])
        XCTAssertEqual(backToSend, [])
    }

    func testBalanceNotEnoughGoesBackToSend() async {
        executor.prepareResults = [.failure(.balanceNotEnough)]
        let vm = makeVM(route: .coreToCore)
        await vm.start()
        XCTAssertEqual(backToSend, [.balanceNotEnough])
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// A source held after a transfer, found at Continue: back to Send, nothing prepared, for both shielded sources.
    func testASourceHeldAtPrepareGoesBackToSendAsHeld() async {
        for route in [SendRoute.shieldedToCore, .shieldedToContact, .identityShieldedToContact] {
            backToSend = []
            executor.prepareResults = [.failure(.sourceHeld)]
            let vm = makeVM(route: route)
            await vm.start()
            XCTAssertEqual(backToSend, [.sourceHeld], "\(route)")
            XCTAssertFalse(vm.isConfirmEnabled, "\(route)")
        }
        XCTAssertEqual(executor.sentCalls, 0)
    }

    // MARK: - Fee failed (AC-01b)

    func testAFeeOrBalanceFailureGoesBackToSendForEverySourceWithNothingPrepared() async {
        for route in [SendRoute.coreToCore, .shieldedToCore, .platformToCore, .identityToCore] {
            for failure in [ExternalSendError.feeUnavailable, .balanceUnavailable] {
                backToSend = []
                executor.prepareResults = [.failure(failure)]
                let vm = makeVM(route: route)
                await vm.start()
                XCTAssertEqual(backToSend, [.feeFailed], "\(route) \(failure)")
                XCTAssertNil(vm.feeText, "\(route) \(failure)")
                XCTAssertFalse(vm.isConfirmEnabled, "\(route) \(failure)")
                await vm.confirm()
            }
        }
        XCTAssertEqual(executor.sentCalls, 0, "nothing is sent")
        XCTAssertEqual(executor.discarded, 0, "nothing was prepared")
    }

    // MARK: - Warnings (AC-16, AC-17, AC-18, AC-09, AC-12, AC-12b)

    func testNoRouteToCoreShowsTheWithdrawalDelaySentence() async {
        for route in [SendRoute.shieldedToCore, .platformToCore, .identityToCore, .coreToCore] {
            let vm = await readyVM(route: route)
            XCTAssertFalse(vm.warnings.contains { $0.contains("This is a withdrawal") }, "\(route): \(vm.warnings)")
        }
        let shielded = await readyVM(route: .shieldedToCore)
        XCTAssertFalse(shielded.warnings.contains { $0.contains("Processing time") }, "\(shielded.warnings)")
    }

    /// Owner review O7: From "Shielded balance"; exactly the "not instant" info notice, then the public notice in
    /// its Core wording, no Processing time.
    func testShieldedToCoreShowsFromShieldedBalanceAndExactlyTheTwoNotices() async {
        let vm = await readyVM(route: .shieldedToCore)
        XCTAssertEqual(vm.fromText, "Shielded balance")
        XCTAssertEqual(vm.warningItems.map(\.style), [.info, .publicExposure])
        XCTAssertEqual(vm.warnings, [
            "When sending from Shielded balance, the transaction is not instant and takes some time",
            "When sending from Shielded balance to Core the amount and destination becomes public"
        ])
        XCTAssertEqual(vm.warningItems.map(\.subtitle), [nil, nil])
    }

    func testEveryShieldedRouteShowsFromShieldedBalance() async {
        for route in [SendRoute.shieldedToShielded, .shieldedToPlatform, .shieldedToIdentity] {
            let vm = await readyVM(route: route)
            XCTAssertEqual(vm.fromText, "Shielded balance", "\(route)")
        }
    }

    func testShieldedToNonShieldedWarnsThatAmountAndDestinationBecomePublic() async {
        let text = "Sending from Shielded to an address that is not Shielded makes the amount and the "
            + "destination public."
        for route in [SendRoute.shieldedToPlatform, .shieldedToIdentity] {
            let vm = await readyVM(route: route)
            XCTAssertTrue(vm.warnings.contains(text), "\(route): \(vm.warnings)")
        }
        let toShielded = await readyVM(route: .shieldedToShielded)
        XCTAssertFalse(toShielded.warnings.contains(text))
    }

    func testExistingSendWarningsStayInTheirOldWording() async {
        let core = await readyVM(route: .coreToCore)
        XCTAssertTrue(core.warnings.contains { $0.contains("Double-check the address") }, "\(core.warnings)")

        // Max fills the balance less the fee, and the executor drains the wallet.
        let drain = await readyVM(route: .coreToShielded, amount: coreBalance - fee, isMax: true)
        XCTAssertTrue(drain.warnings.contains { $0.contains("Sends all eligible Core funds") },
                      "\(drain.warnings)")
        let notMax = await readyVM(route: .coreToShielded, amount: coreBalance)
        XCTAssertFalse(notMax.warnings.contains { $0.contains("Sends all eligible Core funds") },
                       "\(notMax.warnings)")

        let platform = await readyVM(route: .platformToCore)
        XCTAssertTrue(platform.warnings.contains { $0.contains("Processing time") }, "\(platform.warnings)")
    }

    func testEveryWarningThatAppliesIsStacked() async {
        let amount = shieldedBalance - fee
        let expected = SendPairPolicy.warnings(source: .shielded, destination: coreDestination, isMax: true)
        XCTAssertGreaterThan(expected.count, 1)
        let vm = await readyVM(route: .shieldedToCore, amount: amount, isMax: true)
        XCTAssertEqual(vm.warnings.count, expected.count, "\(vm.warnings)")
        XCTAssertEqual(Set(vm.warnings).count, vm.warnings.count, "no warning is repeated")
    }

    func testIdentityAmountLeavingLessThanTheReserveWarnsDashPayMayStop() async {
        let reserveText = "This leaves less than the DashPay reserve."
        let feeCredits: UInt64 = 1_000_000
        let amount: UInt64 = 1_000_000
        let below = amount * 1000 + feeCredits + IdentityCreditBalance.lowBalance / 2
        let low = await readyVM(route: .identityToCore, amount: amount, identityCredits: below, feeToUse: feeCredits)
        XCTAssertTrue(low.warnings.contains { $0.hasPrefix(reserveText) }, "\(low.warnings)")

        let above = amount * 1000 + feeCredits + IdentityCreditBalance.lowBalance * 2
        let fine = await readyVM(route: .identityToCore, amount: amount, identityCredits: above, feeToUse: feeCredits)
        XCTAssertFalse(fine.warnings.contains { $0.hasPrefix(reserveText) }, "\(fine.warnings)")
    }

    /// O63: an Identity Max that Confirm's own balance read shows dipping into the reserve is not offered: it is
    /// discarded and Send plans Max again. A typed amount in the same state is only warned.
    func testAnIdentityMaxThatTheConfirmReadShowsDippingIntoTheReserveReturnsToSend() async {
        let feeCredits: UInt64 = 1_000_000
        let amount: UInt64 = 1_000_000
        let below = amount * 1000 + feeCredits + IdentityCreditBalance.lowBalance / 2
        executor.prepareResults = [.success(feeCredits)]
        let max = makeVM(route: .identityToCore, amount: amount, isMax: true, identityCredits: below)
        await max.start()
        XCTAssertNotEqual(max.state, .ready)
        XCTAssertFalse(max.isConfirmEnabled)
        XCTAssertEqual(backToSend, [.balanceNotEnough])
        XCTAssertEqual(executor.discarded, 1)
        XCTAssertEqual(executor.sentCalls, 0)

        let typed = await readyVM(route: .identityToCore, amount: amount, identityCredits: below, feeToUse: feeCredits)
        XCTAssertTrue(typed.isConfirmEnabled)
    }

    /// A refusal that needs no PIN, raised while preparing, is the send's outcome in its own words (Send failed, with
    /// Retry), not a return to Send as a fee failure.
    func testARefusalBeforeThePINIsReportedAsNotSent() async {
        executor.prepareResults = [.failure(.refused(.offline))]
        let vm = makeVM(route: .coreToCore)
        await vm.start()
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertEqual(backToSend, [])
        guard outcomes.count == 1, case .notSent(.offline) = outcomes[0] else {
            return XCTFail("expected one not-sent offline outcome, got \(outcomes)")
        }
        XCTAssertEqual(executor.sentCalls, 0)
    }

    /// The same refusal found by Confirm's Send before its prompt is the send's outcome too: the prepared send is
    /// dropped and nothing is sent.
    func testARefusalAtSendBeforeThePromptIsReportedAsNotSent() async {
        let vm = await readyVM(route: .coreToCore)
        executor.authorizeResults = [.refused(.notSent(.offline))]

        await vm.confirm()

        XCTAssertEqual(executor.events, [.authorize])
        XCTAssertEqual(executor.discarded, 0, "the executor dropped the prepared send itself")
        XCTAssertEqual(backToSend, [])
        guard outcomes.count == 1, case .notSent(.offline) = outcomes[0] else {
            return XCTFail("expected one not-sent offline outcome, got \(outcomes)")
        }
        await vm.confirm()
        XCTAssertEqual(executor.events, [.authorize], "a second tap asks nothing")
    }

    /// A sheet closed while the prompt was up sends nothing, even when the prompt then passes.
    func testCancelWhileThePromptIsUpSendsNothing() async {
        let vm = await readyVM(route: .coreToCore)
        executor.holdAuthorize = true
        let first = Task { await vm.confirm() }
        while vm.state != .authorizing { await Task.yield() }

        vm.cancel()
        executor.releaseAuthorize()
        await first.value

        XCTAssertEqual(executor.events, [.authorize])
        XCTAssertEqual(executor.discarded, 1)
        XCTAssertEqual(backToSend, [.cancelled])
        XCTAssertTrue(outcomes.isEmpty)
    }

    /// An Identity Max whose balance Confirm cannot read is not offered either (dispatch would refuse it): Send shows
    /// that the fee could not be calculated.
    func testAnIdentityMaxWhoseBalanceConfirmCannotReadReturnsToSend() async {
        executor.prepareResults = [.success(fee)]
        let vm = makeVM(route: .identityToCore, isMax: true, balances: FakeBalances(values: [:]))
        await vm.start()
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertEqual(backToSend, [.feeFailed])
        XCTAssertEqual(executor.discarded, 1)
    }

    /// A typed Identity amount is offered only while Confirm's own balance read pays it: one the balance no longer pays
    /// goes back as not enough, and a balance that cannot be read as the fee failure.
    func testATypedIdentityAmountTheConfirmReadDoesNotPayReturnsToSend() async {
        let feeCredits: UInt64 = 1_000_000
        let amount: UInt64 = 1_000_000
        executor.prepareResults = [.success(feeCredits)]
        let short = makeVM(route: .identityToCore, amount: amount, identityCredits: amount * 1000)
        await short.start()
        XCTAssertFalse(short.isConfirmEnabled)
        XCTAssertEqual(backToSend, [.balanceNotEnough])

        executor.prepareResults = [.success(feeCredits)]
        let unread = makeVM(route: .identityToCore, amount: amount, balances: FakeBalances(values: [:]))
        await unread.start()
        XCTAssertFalse(unread.isConfirmEnabled)
        XCTAssertEqual(backToSend, [.balanceNotEnough, .feeFailed])
        XCTAssertEqual(executor.discarded, 2)
    }

    func testSomeoneElsesIdentityShowsTheUsernameAndNoBalanceStatement() async {
        let recipient = IdentityRecipient(id: "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn", username: "bob",
                                          isOwnCurrentIdentity: false)
        let vm = await readyVM(route: .platformToIdentity, recipient: recipient)
        XCTAssertTrue(vm.toText.hasPrefix("bob"), vm.toText)
        XCTAssertFalse(vm.warnings.contains { $0.contains("identity balance") }, "\(vm.warnings)")
    }

    func testSomeoneElsesIdentityWithoutAUsernameShowsNoBalanceStatement() async {
        let recipient = IdentityRecipient(id: "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn", username: nil,
                                          isOwnCurrentIdentity: false)
        let vm = await readyVM(route: .shieldedToIdentity, recipient: recipient)
        XCTAssertFalse(vm.warnings.contains { $0.contains("identity's balance") }, "\(vm.warnings)")
    }

    func testOwnIdentityIsYourIdentityAndStatesTheTopUp() async {
        let recipient = IdentityRecipient(id: ownID, username: "me", isOwnCurrentIdentity: true)
        for route in [SendRoute.coreToIdentity, .shieldedToIdentity, .platformToIdentity] {
            let vm = await readyVM(route: route, recipient: recipient)
            XCTAssertTrue(vm.toText.hasPrefix("Your identity"), "\(route): \(vm.toText)")
            XCTAssertTrue(vm.warnings.contains("This tops up your own Identity credits."), "\(vm.warnings)")
        }
    }

    /// The name and the top-up note follow the fact Send decided the route with, not the lookup's own read.
    func testOwnIdentityFollowsSendsFactNotTheLookups() async {
        let lookupSaysOwn = IdentityRecipient(id: ownID, username: "me", isOwnCurrentIdentity: true)
        let notOwn = await readyVM(route: .coreToIdentity, recipient: lookupSaysOwn, isOwnIdentityDestination: false)
        XCTAssertFalse(notOwn.toText.hasPrefix("Your identity"), notOwn.toText)
        XCTAssertFalse(notOwn.warnings.contains("This tops up your own Identity credits."), "\(notOwn.warnings)")

        let lookupSaysOther = IdentityRecipient(id: ownID, username: "me", isOwnCurrentIdentity: false)
        let own = await readyVM(route: .coreToIdentity, recipient: lookupSaysOther, isOwnIdentityDestination: true)
        XCTAssertTrue(own.toText.hasPrefix("Your identity"), own.toText)
        XCTAssertTrue(own.warnings.contains("This tops up your own Identity credits."), "\(own.warnings)")
    }

    // MARK: - A link's label and message, a payment request's merchant and memo (AC-15)

    /// The label is the sender's own text: To names it as unverified, as an unsigned request's name.
    func testALabelledLinkShowsItsLabelInToAndItsMessageAsAnInfoLine() async {
        let labelled = Destination(type: .coreAddress, text: coreDestination.text, label: "Coffee Shop",
                                   message: "Table 4")
        let vm = await readyVM(route: .coreToCore, destination: labelled)
        XCTAssertTrue(vm.toText.hasPrefix("Unverified recipient: Coffee Shop · "), vm.toText)
        XCTAssertTrue(vm.toText.contains("…"), vm.toText)
        XCTAssertTrue(vm.warnings.contains("Unverified note: Table 4"), "\(vm.warnings)")
    }

    /// An unsigned link never names an identity: without a username the To row shows the Identity ID alone, on
    /// every route that pays one, and the link's message is marked unverified.
    func testAnIdentityLinksLabelNeverNamesTheRecipientAndItsMessageIsMarkedUnverified() async {
        let id = "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn"
        let link = Destination(type: .identityID, text: id, label: "Your identity", message: "Top up mine")
        let recipient = IdentityRecipient(id: id, username: nil, isOwnCurrentIdentity: false)
        for route in [SendRoute.platformToIdentity, .shieldedToIdentity, .identityToIdentity, .coreToIdentity] {
            let vm = await readyVM(route: route, destination: link, recipient: recipient)
            XCTAssertFalse(vm.toText.contains("Your identity"), "\(route): \(vm.toText)")
            XCTAssertTrue(vm.toText.hasPrefix("7Zp3Mq"), "\(route): \(vm.toText)")
            XCTAssertTrue(vm.warnings.contains("Unverified note: Top up mine"), "\(route): \(vm.warnings)")
            XCTAssertFalse(vm.warnings.contains("Top up mine"), "\(route): \(vm.warnings)")
        }
    }

    func testAVerifiedPaymentRequestShowsTheMerchantWithTheLock() async {
        let request = Destination(type: .coreAddress, text: coreDestination.text, label: "Merchant",
                                  message: "Order 7", paymentRequestURL: URL(string: "https://merchant.example/r/1"),
                                  isVerifiedMerchant: true)
        let vm = await readyVM(route: .coreToCore, destination: request)
        XCTAssertTrue(vm.toText.hasPrefix("🔒 Merchant · "), vm.toText)
        // Its note is the issuer's text until a signed request (`verifiedRequest`) vouches for it.
        XCTAssertTrue(vm.warnings.contains("Unverified note: Order 7"), "\(vm.warnings)")
    }

    /// A signed request's note is the merchant's, vouched for by its signature: shown as written, not as unverified.
    func testASignedPaymentRequestShowsItsNoteAsWritten() async {
        let details = PaymentDetails(network: "test", outputs: [], memo: "Order 7")
        let box = BIP70ConfirmationBox(Confirmation(
            merchantName: "Shop", isSecure: true,
            recipients: [(address: coreDestination.text, amount: 100_000)],
            amount: 100_000, estimatedFee: 226, network: .testnet, paymentURL: nil, scheme: "dash",
            merchantData: nil, memo: "Order 7", callbackScheme: nil,
            request: PaymentRequest(serializedDetails: details.encoded())))
        let request = Destination(type: .coreAddress, text: coreDestination.text, amountDuffs: 100_000, label: "Shop",
                                  message: "Order 7", paymentRequestURL: URL(string: "https://merchant.example/r/1"),
                                  verifiedRequest: box)
        let vm = await readyVM(route: .coreToCore, destination: request, amount: 100_000)
        XCTAssertTrue(vm.warnings.contains("Order 7"), "\(vm.warnings)")
        XCTAssertFalse(vm.warnings.contains { $0.hasPrefix("Unverified note: ") }, "\(vm.warnings)")
    }

    /// Confirm shows an unsigned request as the old confirm screen does (`BIP70InteractivePolicy`): its name and note
    /// labelled unverified, the note on one line and capped, and every address it pays with the amount it receives.
    func testAnUnsignedPaymentRequestIsLabelledUnverifiedAndListsEveryAddress() async {
        let other = "yRpspK93iBf5kASFGCnmkJ1VFGo2tCdFSW"
        let longNote = "Line one\nline two " + String(repeating: "x", count: 200)
        let details = PaymentDetails(network: "test", outputs: [], memo: longNote)
        let box = BIP70ConfirmationBox(Confirmation(
            merchantName: "Shop", isSecure: false,
            recipients: [(address: coreDestination.text, amount: 60_000), (address: other, amount: 40_000)],
            amount: 100_000, estimatedFee: 226, network: .testnet, paymentURL: nil, scheme: "dash",
            merchantData: nil, memo: longNote, callbackScheme: nil,
            request: PaymentRequest(serializedDetails: details.encoded())))
        let request = Destination(type: .coreAddress, text: coreDestination.text, amountDuffs: 100_000, label: "Shop",
                                  message: longNote, paymentRequestURL: URL(string: "https://merchant.example/r/1"),
                                  verifiedRequest: box)
        let vm = await readyVM(route: .coreToCore, destination: request, amount: 100_000)

        XCTAssertTrue(vm.toText.hasPrefix("Unverified recipient: Shop · "), vm.toText)
        let note = vm.warnings.first { $0.hasPrefix("Unverified note: ") }
        XCTAssertEqual(note?.contains("\n"), false, "\(vm.warnings)")
        XCTAssertEqual(note?.hasSuffix("…"), true, "\(vm.warnings)")
        XCTAssertEqual(note.map { ($0 as NSString).length },
                       ("Unverified note: " as NSString).length + BIP70InteractivePolicy.unverifiedNoteMaxLength)
        let recipients = vm.warnings.first { $0.hasPrefix("This payment goes to 2 addresses.") }
        XCTAssertEqual(recipients?.contains(coreDestination.text), true, "\(vm.warnings)")
        XCTAssertEqual(recipients?.contains(other), true, "\(vm.warnings)")
    }

    // MARK: - The full recipient (AC-01, AC-12)

    func testTappingToShowsTheWholeAddressAndTappingAgainShortensIt() async {
        let vm = await readyVM(route: .coreToCore)
        let short = vm.toText
        XCTAssertFalse(vm.isRecipientExpanded)
        XCTAssertTrue(short.contains("…"), short)

        vm.toggleRecipient()

        XCTAssertTrue(vm.isRecipientExpanded)
        XCTAssertEqual(vm.toText, coreDestination.text)

        vm.toggleRecipient()

        XCTAssertEqual(vm.toText, short)
    }

    func testVoiceOverReadsTheWholeRecipientEitherWay() async {
        let vm = await readyVM(route: .coreToCore)
        XCTAssertEqual(vm.toAccessibilityValue, coreDestination.text)
        vm.toggleRecipient()
        XCTAssertEqual(vm.toAccessibilityValue, coreDestination.text)
    }

    func testAnIdentityRecipientExpandsToTheUsernameAndTheWholeIdentityID() async {
        let id = "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn"
        let recipient = IdentityRecipient(id: id, username: "bob", isOwnCurrentIdentity: false)
        let vm = await readyVM(route: .platformToIdentity, recipient: recipient)

        vm.toggleRecipient()

        XCTAssertEqual(vm.toText, "bob · " + id)
        XCTAssertEqual(vm.toAccessibilityValue, "bob · " + id)
    }

    /// The success screen of a non-Core send shows the send as this sheet does: the whole recipient after its name,
    /// collapsed or not, and the fee with its estimate mark.
    func testSentDetailsAreWhatTheSheetShowsWithTheWholeRecipient() async {
        let id = "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn"
        let recipient = IdentityRecipient(id: id, username: "bob", isOwnCurrentIdentity: false)
        let vm = await readyVM(route: .platformToIdentity, recipient: recipient)
        let date = Date(timeIntervalSince1970: 1_796_000_000)

        let details = vm.sentDetails(at: date)

        XCTAssertEqual(details.amountDuffs, vm.amountDuffs)
        XCTAssertFalse(details.isAmountEstimate, "a typed amount is what was sent")
        XCTAssertEqual(details.fiatText, vm.amountFiatText)
        XCTAssertEqual(details.fromText, vm.fromText)
        XCTAssertEqual(details.toText, "bob · " + id)
        XCTAssertEqual(details.feeText, vm.feeText)
        XCTAssertEqual(details.feeAccessibilityText, vm.feeAccessibilityValue)
        XCTAssertEqual(details.date, date)
        XCTAssertEqual(details.dateText, DWDateFormatter.sharedInstance.longString(from: date))
        XCTAssertFalse(vm.isFeeExact)
        XCTAssertEqual(details.feeText?.hasPrefix("~"), true, details.feeText ?? "nil")
    }

    #if DASHPAY
    // MARK: - A contact payment's figures are its plan's exact credits (MO-1240 AC-1)

    private func contactDestination() throws -> Destination {
        let contact = ContactItem(
            contactIdentityId: Data(repeating: 0xC1, count: 32), relationship: .established, username: "alice",
            profileDisplayName: "Alice Smith", alias: nil, note: nil, isHidden: false, paymentChannelBroken: false,
            avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1_780_000_000),
            incomingCreatedAt: nil, outgoingCreatedAt: nil)
        return Destination(contact: try XCTUnwrap(ContactTarget(contact: contact)))
    }

    /// A plan whose amount and fee are not whole duffs: 0.02000000613 + 0.00114140787 = 0.021141414 DASH.
    private let contactPlan = PlannedShieldedSpend(
        amountCredits: 2_000_000_613, recipientCredits: 2_000_000_613, feeCredits: 114_140_787,
        totalDebitedCredits: 2_114_141_400, digest: Data(repeating: 7, count: 32), nullifiers: [])

    private func contactVM(route: SendRoute, isMax: Bool = false) async throws -> ConfirmViewModel {
        executor.shieldedPlan = contactPlan
        // The duff fields a contact prepare also carries; none of them is shown.
        executor.prepareResults = [.success(114_141)]
        let vm = makeVM(route: route, destination: try contactDestination(), amount: 2_000_000, isMax: isMax)
        await vm.start()
        XCTAssertEqual(vm.state, .ready)
        return vm
    }

    /// The rule: amount, fee and total are the plan's credits, every credit, with no "~" and no "about", on both
    /// routes, typed and Max; the amount's fiat is from the same credits.
    func testAContactPaymentShowsThePlansExactCredits() async throws {
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            for isMax in [false, true] {
                let vm = try await contactVM(route: route, isMax: isMax)
                let label = "\(route) max=\(isMax)"
                XCTAssertEqual(vm.exactAmountFigure, PlatformCreditsFormatter.numberString(2_000_000_613), label)
                XCTAssertEqual(vm.amountText, PlatformCreditsFormatter.dashString(2_000_000_613), label)
                XCTAssertEqual(vm.feeText, PlatformCreditsFormatter.dashString(114_140_787), label)
                XCTAssertEqual(vm.totalText, PlatformCreditsFormatter.dashString(2_114_141_400), label)
                XCTAssertEqual(vm.amountFiatText, "$\(Decimal(2_000_000_613) / 100_000_000_000 * 25)", label)
                XCTAssertTrue(vm.isFeeExact, label)
                XCTAssertFalse(vm.isAmountEstimate, label)
                XCTAssertNil(vm.amountAccessibilityLabel, label)
                XCTAssertEqual(vm.feeAccessibilityValue, vm.feeText, label)
                XCTAssertEqual(vm.totalAccessibilityValue, vm.totalText, label)
                for text in [vm.amountText, vm.feeText, vm.totalText, vm.feeAccessibilityValue,
                             vm.totalAccessibilityValue].compactMap({ $0 }) {
                    XCTAssertFalse(text.contains("~"), "\(label): \(text)")
                    XCTAssertFalse(text.contains("about"), "\(label): \(text)")
                }
            }
        }
    }

    /// A value not divisible by 1000 credits shows its last credits: not the duffs it would round to either way.
    func testAContactPaymentsCreditsBelowADuffAreShown() async throws {
        let vm = try await contactVM(route: .shieldedToContact)
        let separator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(vm.exactAmountFigure, "0\(separator)02000000613")
        XCTAssertEqual(vm.feeText, "0\(separator)00114140787 DASH")
        XCTAssertEqual(vm.totalText, "0\(separator)021141414 DASH")
    }

    /// The success screen shows the payment as Confirm did: the same exact figure, fiat and fee, no estimate.
    func testAContactPaymentsSentDetailsAreItsExactCredits() async throws {
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let vm = try await contactVM(route: route, isMax: true)
            let details = vm.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000))
            XCTAssertEqual(details.exactAmountFigure, vm.exactAmountFigure, "\(route)")
            XCTAssertFalse(details.isAmountEstimate, "\(route)")
            XCTAssertEqual(details.fiatText, vm.amountFiatText, "\(route)")
            XCTAssertEqual(details.feeText, PlatformCreditsFormatter.dashString(114_140_787), "\(route)")
            XCTAssertEqual(details.feeAccessibilityText, details.feeText, "\(route)")
            let spoken = ExactDashAmount.spoken(PlatformCreditsFormatter.numberString(2_000_000_613))
            XCTAssertEqual(details.amountAccessibilityText, [spoken, vm.amountFiatText].compactMap { $0 }
                .joined(separator: ", "), "\(route)")
            XCTAssertFalse(details.amountAccessibilityText.contains("about"), details.amountAccessibilityText)
            XCTAssertEqual(details.sent(at: Date()).exactAmountFigure, details.exactAmountFigure, "a later finish")
        }
    }

    /// The success screen names a contact as Confirm's To row did: its name and its username without «@» or «.dash», not the raw username
    /// the payment was read under.
    func testAContactPaymentsSentDetailsNameTheContactAsConfirmDid() async throws {
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let vm = try await contactVM(route: route)
            let details = vm.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000))
            XCTAssertEqual(details.toText, vm.toText, "\(route)")
            XCTAssertEqual(details.toText, "Alice Smith\nalice", "\(route)")
        }
    }

    /// Every other route keeps its duff figures: no exact figure.
    func testOnlyAContactPaymentShowsAnExactFigure() async {
        executor.shieldedPlan = contactPlan
        let vm = await readyVM(route: .shieldedToPlatform)
        XCTAssertNil(vm.exactAmountFigure)
        XCTAssertNil(vm.sentDetails(at: Date()).exactAmountFigure)
        XCTAssertEqual(vm.amountText, oneDash.formattedDashAmount)
    }
    #endif

    /// Core → Identity pays out another amount than the one shown, typed or Max; a Core → Shielded Max pays what is
    /// left at execution; every other route, the withdrawals to Core included, typed or Max (their Core fee is carried
    /// on top, and a Platform Max goes only at the amount Confirm showed), pays the amount shown.
    func testTheRecipientGetsAnEstimateOnlyWhereThePayoutDiffersFromTheAmount() {
        for route in [SendRoute.coreToCore, .coreToShielded, .coreToIdentity, .shieldedToCore, .shieldedToShielded,
                      .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded,
                      .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform,
                      .identityToIdentity] {
            let always = route == .coreToIdentity
            XCTAssertEqual(ConfirmViewModel.recipientGetsAnEstimate(route, isMax: false), always, "\(route) typed")
            XCTAssertEqual(ConfirmViewModel.recipientGetsAnEstimate(route, isMax: true),
                           always || route == .coreToShielded, "\(route) Max")
        }
    }

    /// What this sheet showed as an estimate stays one on the success screen: a Shielded Max whose sweep was rounded
    /// to duffs. An exact Shielded spend stays exact, a typed withdrawal to Core included (its Core fee is on top).
    func testSentDetailsMarkARoundedSweepAsAnEstimate() async {
        let date = Date(timeIntervalSince1970: 1_796_000_000)
        let withdrawal = await readyVM(route: .shieldedToCore)
        XCTAssertFalse(withdrawal.sentDetails(at: date).isAmountEstimate, "the recipient receives the amount")
        for route in [SendRoute.identityToCore, .platformToCore] {
            let typed = await readyVM(route: route)
            XCTAssertFalse(typed.sentDetails(at: date).isAmountEstimate, "\(route): the recipient receives the amount")
        }

        executor.isAmountRounded = true
        let roundedMax = await readyVM(route: .shieldedToPlatform, isMax: true)
        XCTAssertTrue(roundedMax.sentDetails(at: date).isAmountEstimate, "the sweep was rounded to duffs")

        executor.isAmountRounded = false
        let exact = await readyVM(route: .shieldedToPlatform)
        XCTAssertFalse(exact.sentDetails(at: date).isAmountEstimate)
    }

    /// A Core → Shielded Max shields what the drain picks at build time: an estimate, marked and read so. A Platform →
    /// Core Max submits the amount Confirm showed: exact.
    func testSentDetailsOfAMaxWithAnEstimatedFeeMarkTheAmountAsAnEstimate() async {
        let platformToCoreMax = await readyVM(route: .platformToCore, amount: 1_000_000, isMax: true)
        let exactMax = platformToCoreMax.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertFalse(exactMax.isAmountEstimate, "a Platform → Core Max submits the confirmed amount")
        XCTAssertFalse(exactMax.amountAccessibilityText.contains("about "), exactMax.amountAccessibilityText)
        if let fiat = exactMax.fiatText { XCTAssertFalse(fiat.hasPrefix("~ "), fiat) }

        executor = FakeExecutor()
        let estimated = await readyVM(route: .coreToShielded, amount: 1_000_000, isMax: true)
        let details = estimated.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000))
        XCTAssertTrue(details.isAmountEstimate)
        XCTAssertTrue(details.amountAccessibilityText.hasPrefix("about "), details.amountAccessibilityText)
        XCTAssertTrue(details.amountAccessibilityText.contains(
            SendSuccessDetails.amountFigure(of: estimated.amountDuffs) + " DASH"), details.amountAccessibilityText)
        if let fiat = details.fiatText { XCTAssertTrue(fiat.hasPrefix("~ "), fiat) }
        XCTAssertEqual(details.amountAccessibilityText.components(separatedBy: "about ").count - 1,
                       details.fiatText == nil ? 1 : 2, "the fiat value is read as an estimate too")

        executor = FakeExecutor()
        let platformMax = await readyVM(route: .platformToPlatform, amount: 1_000_000, isMax: true)
        XCTAssertFalse(platformMax.sentDetails(at: Date()).isAmountEstimate, "a Platform transfer sends the amount")
        executor = FakeExecutor()
        let exact = await readyVM(route: .shieldedToCore, amount: 1_000_000, isMax: true)
        XCTAssertFalse(exact.sentDetails(at: Date()).isAmountEstimate, "a Shielded fee is exact")
        executor = FakeExecutor()
        let typed = await readyVM(route: .platformToCore, amount: 1_000_000)
        XCTAssertFalse(typed.sentDetails(at: Date()).isAmountEstimate, "a typed withdrawal carries its Core fee on top")
        executor = FakeExecutor()
        let identity = await readyVM(route: .identityToCore, amount: 1_000_000)
        XCTAssertFalse(identity.sentDetails(at: Date()).isAmountEstimate, "an identity withdrawal too")
        executor = FakeExecutor()
        let toIdentity = await readyVM(route: .coreToIdentity, amount: 1_000_000)
        XCTAssertTrue(toIdentity.sentDetails(at: Date()).isAmountEstimate, "the identity gets the unused fee too")
        executor = FakeExecutor()
        let identityTransfer = await readyVM(route: .identityToPlatform, amount: 1_000_000, isMax: true)
        XCTAssertFalse(identityTransfer.sentDetails(at: Date()).isAmountEstimate,
                       "an identity sends its amount and pays the fee apart")
    }

    func testAPaymentRequestExpandsToTheMerchantTheWholeAddressAndTheRequestURL() async {
        let url = "https://merchant.example/r/1"
        let request = Destination(type: .coreAddress, text: coreDestination.text, label: "Merchant",
                                  paymentRequestURL: URL(string: url), isVerifiedMerchant: true)
        let vm = await readyVM(route: .coreToCore, destination: request)
        XCTAssertFalse(vm.toText.contains(url), vm.toText)

        vm.toggleRecipient()

        XCTAssertEqual(vm.toText, "🔒 Merchant · " + coreDestination.text + "\n" + url)
    }

    func testAnAddressWithoutALabelShowsOnlyTheShortAddress() async {
        let vm = await readyVM(route: .coreToCore)
        XCTAssertFalse(vm.toText.contains(" · "), vm.toText)
    }

    // MARK: - Who pays the Platform fee on a Core asset lock

    /// The identity receives at least the typed amount: the top-up's Platform fee is in the fee row on top of it,
    /// and no note says the identity receives less.
    func testCoreToIdentityShowsTheTypedAmountAndThePlatformFeeInTheFeeRow() async {
        let minerFee: UInt64 = 2_250
        let fee = ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs + minerFee
        let vm = await readyVM(route: .coreToIdentity, amount: oneDash, feeToUse: fee)
        XCTAssertEqual(vm.amountText, oneDash.formattedDashAmount)
        XCTAssertEqual(vm.feeText, "~ " + fee.formattedDashAmount)
        XCTAssertEqual(vm.totalText, "~ " + (oneDash + fee).formattedDashAmount, "the total is what leaves the wallet")
    }

    func testNoRouteSaysThePlatformFeeComesOutOfTheAmount() async {
        let routes: [SendRoute] = [
            .coreToIdentity, .coreToCore, .coreToShielded, .platformToIdentity, .shieldedToPlatform
        ]
        for route in routes {
            let vm = await readyVM(route: route)
            let mentionsPlatformFee = vm.warnings.contains {
                $0.hasPrefix("The Platform fee is taken")
            }
            XCTAssertFalse(mentionsPlatformFee, "\(route): \(vm.warnings)")
        }
    }

    /// The lock carries Platform's minimum top-up fee and Platform charges less, so the identity gets the rest: Confirm
    /// says so for Core -> Identity, to the holder's own identity and to someone else's.
    func testCoreToIdentityStatesThatTheUnusedPlatformFeeGoesToTheIdentity() async {
        let note = "Any unused part of the Platform fee goes to the identity."
        let recipients = [
            IdentityRecipient(id: ownID, username: "me", isOwnCurrentIdentity: true),
            IdentityRecipient(id: "7Zp3MqIdentityIDxxxxxxxxxxxxxxxxxxxxxxoVyBn", username: "bob",
                              isOwnCurrentIdentity: false)
        ]
        for recipient in recipients {
            let vm = await readyVM(route: .coreToIdentity, recipient: recipient)
            XCTAssertEqual(vm.warningItems.filter { $0.title == note }.count, 1, "\(vm.warnings)")
            XCTAssertEqual(vm.warningItems.first { $0.title == note }?.style, .info)
        }
    }

    func testNoOtherRouteMentionsTheUnusedPlatformFee() async {
        let routes: [SendRoute] = [
            .coreToCore, .coreToShielded, .coreToPlatform, .shieldedToCore, .shieldedToShielded, .shieldedToPlatform,
            .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
            .identityToCore, .identityToPlatform, .identityToIdentity
        ]
        for route in routes {
            let vm = await readyVM(route: route)
            XCTAssertFalse(vm.warnings.contains { $0.contains("unused part of the Platform fee") },
                           "\(route): \(vm.warnings)")
        }
    }

    // MARK: - The sheet's bound

    /// The sheet lowers its bound only for an overflow that lasts: the first report starts one wait, reports that keep
    /// coming (every layout) do not restart it and only update the overflow it applies, and a report that the body
    /// fits ends it.
    func testTheSheetsOverflowWaitSettlesWhileReportsKeepComing() {
        var settle = OverflowSettle()
        XCTAssertEqual(settle.report(0), .keep, "fits: nothing to wait for")
        XCTAssertEqual(settle.report(40), .start)
        for overflow in [41, 42, 43] as [CGFloat] {
            XCTAssertEqual(settle.report(overflow), .keep, "a later report never restarts the wait")
        }
        XCTAssertEqual(settle.fire(), 43, "the latest overflow is applied")
        XCTAssertNil(settle.fire())
        XCTAssertEqual(settle.report(30), .start)
        XCTAssertEqual(settle.report(0.2), .cancel, "the body came to fit")
        XCTAssertNil(settle.fire())

        // The sheet left the screen while a wait ran: shown again, the first overflow starts a new wait.
        XCTAssertEqual(settle.report(25), .start)
        settle.reset()
        XCTAssertNil(settle.fire())
        XCTAssertEqual(settle.report(26), .start)
    }

    // MARK: - Cancel (ADR-0039)

    func testCancelDiscardsThePreparedSendAndReturnsToSendWithNothingSent() async {
        let vm = await readyVM(route: .coreToCore)
        vm.cancel()
        XCTAssertEqual(executor.discarded, 1)
        XCTAssertEqual(backToSend, [.cancelled])
        XCTAssertEqual(executor.sentCalls, 0)
        XCTAssertTrue(outcomes.isEmpty)
    }

    /// The way back to Send is taken once: a second Cancel, or a Cancel after a failure already went back, hands on
    /// nothing more.
    func testTheWayBackToSendIsTakenOnce() async {
        let vm = await readyVM(route: .coreToCore)
        vm.cancel()
        vm.cancel()
        XCTAssertEqual(backToSend, [.cancelled])
        XCTAssertEqual(executor.discarded, 1)

        backToSend = []
        executor.prepareResults = [.failure(.feeUnavailable)]
        let failed = makeVM(route: .coreToCore)
        await failed.start()
        failed.cancel()
        XCTAssertEqual(backToSend, [.feeFailed])
    }

    // MARK: - Confirm and Sending (SCR-08)

    func testConfirmShowsSendingThenHandsTheOutcomeOnExactlyOnce() async {
        executor.sendOutcome = .sent
        let vm = await readyVM(route: .coreToCore)
        await vm.confirm()
        XCTAssertEqual(executor.sentCalls, 1)
        XCTAssertEqual(outcomes.count, 1)
        guard case .sent? = outcomes.first else { return XCTFail("expected .sent, got \(outcomes)") }
        XCTAssertEqual(executor.discarded, 0)
    }

    func testSendingLocksTheSheetHidesCancelAndDisablesConfirmUntilTheOutcome() async {
        executor.holdSend = true
        executor.sendOutcome = .inFlight
        let vm = await readyVM(route: .coreToCore)
        XCTAssertFalse(vm.isDismissLocked)
        XCTAssertTrue(vm.isCancelVisible)
        let sending = Task { await vm.confirm() }
        await waitUntil { self.executor.sentCalls == 1 }
        XCTAssertEqual(vm.state, .sending)
        XCTAssertTrue(vm.isDismissLocked)
        XCTAssertFalse(vm.isCancelVisible)
        XCTAssertFalse(vm.isConfirmEnabled)
        XCTAssertTrue(outcomes.isEmpty)
        vm.cancel()
        XCTAssertEqual(executor.discarded, 0, "Cancel does nothing while sending")
        XCTAssertTrue(backToSend.isEmpty)
        executor.releaseSend()
        await sending.value
        guard case .inFlight? = outcomes.first else { return XCTFail("expected .inFlight, got \(outcomes)") }
        XCTAssertEqual(outcomes.count, 1)
    }

    func testCloseWhileWaitingForTheNetworkHandsInFlightOnceAndTheLateOutcomeOnce() async {
        executor.holdSend = true
        executor.reportsSlowNetwork = true
        executor.sendOutcome = .notSent(.offline)
        let vm = await readyVM(route: .coreToShielded)
        var late: [SendOutcome] = []
        vm.onLateOutcome = { late.append($0) }
        let sending = Task { await vm.confirm() }
        await waitUntil { vm.isWaitingForNetwork }
        XCTAssertEqual(vm.state, .sending)
        XCTAssertTrue(outcomes.isEmpty)

        vm.closeWhileWaitingForNetwork()
        vm.closeWhileWaitingForNetwork()
        guard case .inFlight? = outcomes.first else { return XCTFail("expected .inFlight, got \(outcomes)") }
        XCTAssertEqual(outcomes.count, 1)

        executor.releaseSend()
        await sending.value
        XCTAssertEqual(outcomes.count, 1, "the send's own result no longer reaches the flow")
        guard case .notSent(.offline)? = late.first else { return XCTFail("expected the late .notSent, got \(late)") }
        XCTAssertEqual(late.count, 1, "reported once, not dropped")
    }

    /// A send that returned after the network wait was shown hands on its own outcome only: a Close that arrives
    /// while the sheet goes away adds no `inFlight`.
    func testCloseAfterTheSendReturnedHandsOnNothingMore() async {
        executor.holdSend = true
        executor.reportsSlowNetwork = true
        executor.sendOutcome = .sent
        let vm = await readyVM(route: .coreToShielded)
        let sending = Task { await vm.confirm() }
        await waitUntil { vm.isWaitingForNetwork }
        executor.releaseSend()
        await sending.value
        XCTAssertFalse(vm.isWaitingForNetwork)
        executor.lastSent?.onSlowNetwork?()
        XCTAssertFalse(vm.isWaitingForNetwork, "a late slow-network report does not reopen the wait")
        vm.closeWhileWaitingForNetwork()
        XCTAssertEqual(outcomes.count, 1)
        guard case .sent? = outcomes.first else { return XCTFail("expected .sent, got \(outcomes)") }
    }

    func testCloseDoesNothingBeforeTheNetworkWaitIsReported() async {
        executor.holdSend = true
        executor.sendOutcome = .sent
        let vm = await readyVM(route: .coreToShielded)
        let sending = Task { await vm.confirm() }
        await waitUntil { self.executor.sentCalls == 1 }
        XCTAssertFalse(vm.isWaitingForNetwork)
        vm.closeWhileWaitingForNetwork()
        XCTAssertTrue(outcomes.isEmpty)
        executor.releaseSend()
        await sending.value
        guard case .sent? = outcomes.first else { return XCTFail("expected .sent, got \(outcomes)") }
    }

    /// A Max not confirmed at send sent nothing and is an outcome like any other, so Send failed says why.
    func testAMaxNotConfirmedAtDispatchIsHandedOnAsAnOutcome() async {
        executor.sendOutcome = .notSent(.balanceChanged)
        let vm = await readyVM(route: .platformToCore, isMax: true)
        await vm.confirm()
        guard case .notSent(.balanceChanged)? = outcomes.first else { return XCTFail("got \(outcomes)") }
        XCTAssertTrue(backToSend.isEmpty)
    }

    func testNotSentOutcomeIsHandedOnUnchanged() async {
        executor.sendOutcome = .notSent(.offline)
        let vm = await readyVM(route: .coreToCore)
        await vm.confirm()
        guard case .notSent(.offline)? = outcomes.first else { return XCTFail("got \(outcomes)") }
    }

    func testDoubleTapOnConfirmSendsOnce() async {
        executor.holdSend = true
        executor.sendOutcome = .sent
        let vm = await readyVM(route: .coreToCore)
        let first = Task { await vm.confirm() }
        await waitUntil { self.executor.sentCalls == 1 }
        await vm.confirm()
        executor.releaseSend()
        await first.value
        XCTAssertEqual(executor.sentCalls, 1)
        XCTAssertEqual(outcomes.count, 1)
    }

    func testConfirmBeforeReadySendsNothing() async {
        let vm = makeVM(route: .coreToCore)
        await vm.confirm()
        XCTAssertEqual(executor.sentCalls, 0)
        XCTAssertTrue(outcomes.isEmpty)
    }

    // MARK: - Helpers

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "condition not reached")
    }
}

// MARK: - Fakes

/// The executor at its protocol: returns the queued prepare results, counts calls, and can hold `send`.
/// `PreparedExternalSend` is built through its initializer, which the production side exposes to the module.
@MainActor
private final class FakeExecutor: ExternalSendExecuting {
    struct PrepareCall: Equatable {
        let route: SendRoute
        let destination: Destination
        let amount: UInt64
        let isMax: Bool
        let sweepCredits: UInt64?
    }

    var prepareResults: [Result<UInt64, ExternalSendError>] = []
    var sendOutcome: SendOutcome = .sent
    /// Taken from the amount for what the recipient receives, as a Shielded withdrawal's Core fee is.
    /// The prepared amount or fee was rounded from the plan's credits.
    var isRounded = false
    /// The prepared amount itself was rounded from the plan's credits.
    var isAmountRounded = false
    /// The SDK plan a prepared Shielded-source send carries (a contact payment's).
    var shieldedPlan: PlannedShieldedSpend?
    /// Holds `prepare` until `releasePrepare`, to leave Confirm while it plans.
    var holdPrepare = false
    private var prepareGate: CheckedContinuation<Void, Never>?
    /// Whether the preparation's task was cancelled once `prepare` was released.
    private(set) var sawPrepareCancelled: Bool?
    var isPrepareHeld: Bool { prepareGate != nil }
    func releasePrepare() {
        prepareGate?.resume()
        prepareGate = nil
    }
    var holdSend = false
    /// The send reports a late lock proof (as the executor does past its delay) before it holds.
    var reportsSlowNetwork = false
    private(set) var prepareCalls: [PrepareCall] = []
    enum Event: Equatable { case authorize, send }

    /// What `authorize` answers, one per call; none left authorizes.
    var authorizeResults: [ConfirmAuthorization] = []
    /// Holds `authorize` in its checks, before the prompt opens, until `releaseChecks`.
    var holdChecks = false
    /// Holds `authorize` with the prompt up, until `releaseAuthorize`.
    var holdAuthorize = false
    private var checksGate: CheckedContinuation<Void, Never>?
    var isHoldingChecks: Bool { checksGate != nil }
    private(set) var events: [Event] = []
    private(set) var sentCalls = 0
    /// The last send handed to `send`, so a test can fire its callbacks after it returned.
    private(set) var lastSent: PreparedExternalSend?
    private(set) var discarded = 0
    private var gate: CheckedContinuation<Void, Never>?
    private var authorizeGate: CheckedContinuation<Void, Never>?

    private(set) var owners: [CreditSendDestinationOwner] = []

    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> PreparedExternalSend {
        owners.append(destinationOwner)
        prepareCalls.append(PrepareCall(
            route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits))
        if holdPrepare {
            await withCheckedContinuation { prepareGate = $0 }
            sawPrepareCancelled = Task.isCancelled
        }
        guard !prepareResults.isEmpty else { throw ExternalSendError.feeUnavailable }
        switch prepareResults.removeFirst() {
        case .success(let fee):
            return PreparedExternalSend(
                route: route, amount: amount, fee: fee, isRounded: isRounded,
                isAmountRounded: isAmountRounded, isMax: isMax, shieldedPlan: shieldedPlan,
                plan: .routed(destination: destination))
        case .failure(let error):
            throw error
        }
    }

    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization {
        events.append(.authorize)
        if holdChecks { await withCheckedContinuation { checksGate = $0 } }
        let result = authorizeResults.isEmpty ? .authorized : authorizeResults.removeFirst()
        guard case .authorized = result else { return result }
        promptOpens()
        if holdAuthorize { await withCheckedContinuation { authorizeGate = $0 } }
        return result
    }

    func releaseChecks() {
        checksGate?.resume()
        checksGate = nil
    }

    func releaseAuthorize() {
        authorizeGate?.resume()
        authorizeGate = nil
    }

    func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
        events.append(.send)
        sentCalls += 1
        lastSent = prepared
        if reportsSlowNetwork { prepared.onSlowNetwork?() }
        if holdSend { await withCheckedContinuation { gate = $0 } }
        return sendOutcome
    }

    func discard(_ prepared: PreparedExternalSend) {
        discarded += 1
    }

    func releaseSend() {
        gate?.resume()
        gate = nil
    }
}

/// The identity balance read suspends until `release`; every other source reads nothing.
@MainActor
private final class HeldIdentityBalance: ExternalSendBalanceReading {
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }

    func spendableBalance(of source: SendSource) async -> UInt64? {
        guard source == .identity else { return nil }
        await withCheckedContinuation { held = $0 }
        return 5_000_000_000
    }

    func release() {
        held?.resume()
        held = nil
    }
}

private struct FakeBalances: ExternalSendBalanceReading {
    let values: [SendSource: UInt64]

    func spendableBalance(of source: SendSource) async -> UInt64? { values[source] }
}

/// A fixed rate of `rate` local units per DASH; no rate answers nil everywhere.
private struct FakeConverter: SendAmountConverting {
    let rate: Decimal?

    func fiat(forDuffs duffs: UInt64) -> Decimal? { rate.map { Decimal(duffs) / 100_000_000 * $0 } }
    func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
    func fiatText(forDuffs duffs: UInt64) -> String? { fiat(forDuffs: duffs).map { "$\($0)" } }
    func fiatText(forCredits credits: UInt64) -> String? { rate.map { "$\(Decimal(credits) / 100_000_000_000 * $0)" } }
}
