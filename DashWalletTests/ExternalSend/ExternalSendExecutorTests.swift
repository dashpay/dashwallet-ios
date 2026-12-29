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
import SwiftDashSDK
import XCTest

/// The Core-, Shielded- and Platform-source routes of the external send executor and its shared skeleton (AC-01,
/// AC-01b, AC-19, ADR-0039, ADR-0040, ADR-0093): prepare on Continue without a prompt (built and signed, never
/// broadcast) with the binding fee, ask for the PIN on Confirm's Send for the whole debit (`authorize`), broadcast
/// only on `send`, one of four outcomes, one log line per outcome.
///
/// The executor, `AuthenticationGate`, `AmountRules`, `SendOutcome` and `PreparedStandardSend` (its broadcast state
/// machine) are production. Only the edges are scripted: the PIN prompt (`SendAuthenticationPrompting`), the
/// `WalletSendService` standard-send seam, the asset-lock / `ShieldedTransferCoordinator` seam, the fee estimate
/// and the balance read. The Shielded/Platform sources add two more: the `ShieldedTransferCoordinator` `perform*`
/// calls (`ShieldedPlatformSending`) and the identity top-up from credits (`IdentityTopUpFromCreditsSending`). The
/// Identity source adds the identity credit paths (`IdentityCreditsSending`); its amounts, fees and balance are in
/// credits.
@MainActor
final class ExternalSendExecutorTests: XCTestCase {
    private typealias CoordinatorError = ShieldedTransferCoordinator.CoordinatorError
    private typealias SenderError = SwiftDashSDKTransactionSender.SendError

    private static let walletSendDomain = "org.dashfoundation.dash.wallet-send-service"
    private static let coreAddress = "yQ9ZGPBVPgqz1oTRsUwbL9uMyKJ4jXUp6C"
    private static let amount: UInt64 = 1_000_000
    private static let coreFee: UInt64 = 226
    private static let twoStepFee: UInt64 = 4_100

    /// Platform's minimum address-funds output as the SDK reads it (500,000 credits); a test that needs another
    /// answer sets it.
    private var savedMinOutput: (() -> UInt64?)?

    override func setUp() {
        super.setUp()
        savedMinOutput = ExternalSendFeeEstimator.minOutputCredits
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
    }

    override func tearDown() {
        if let savedMinOutput { ExternalSendFeeEstimator.minOutputCredits = savedMinOutput }
        super.tearDown()
    }

    private let twoStepRoutes: [SendRoute] = [.coreToShielded, .coreToIdentity, .coreToPlatform]

    /// Routes the coordinator's `perform*` calls carry. A Platform-source Identity destination goes through the
    /// identity top-up.
    private let shieldedCoordinatorRoutes: [SendRoute] = [
        .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity
    ]
    private let platformCoordinatorRoutes: [SendRoute] = [.platformToCore, .platformToShielded, .platformToPlatform]
    private let identityTopUpRoutes: [SendRoute] = [.platformToIdentity]
    private var coordinatorRoutes: [SendRoute] { shieldedCoordinatorRoutes + platformCoordinatorRoutes }
    private var creditRoutes: [SendRoute] { coordinatorRoutes + identityTopUpRoutes }
    /// The credit routes prepare checks against the aggregate balance; Platform to Core and to a Platform address ask
    /// the SDK's preflight of the amount instead (`testPlatformToCoreFitsByTheSDKPreflightNotByTheDuffAggregate`),
    /// Platform to Shielded the SDK's shield capacity (`testAPlatformToShieldedMaxIsHeldToTheCapacityNotTheDuffAggregate`),
    /// and a Shielded source the SDK's plan of its notes (`testShieldedPlanRefusalsAtContinue`).
    private var aggregateCheckedCreditRoutes: [SendRoute] {
        creditRoutes.filter { !$0.isDecidedBySDKPreflight && !$0.isFundedByShieldCapacity && $0.source != .shielded }
    }
    /// The credit routes whose fee prepare takes from the estimator or the Platform preflight; a Shielded source's is
    /// its SDK plan's.
    private var estimatedCreditRoutes: [SendRoute] { creditRoutes.filter { $0.source != .shielded } }
    private let identityRoutes: [SendRoute] = [.identityToCore, .identityToPlatform, .identityToIdentity]

    /// Identity amounts, fees and balances are credits (`AmountRules`). 2,000,000,000 credits is 2,000,000 duffs.
    private static let identityAmount: UInt64 = 2_000_000_000
    private static let identityFee: UInt64 = 400_000_000
    private static let identityBalance: UInt64 = 5_000_000_000

    // MARK: - Scripted edges

    private func walletSendError(_ code: Int) -> NSError {
        NSError(domain: Self.walletSendDomain, code: code)
    }

    private let cancelledCode = 1
    private let failedCode = 2
    private let offlineCode = 8
    private let rejectedCode = 9
    private let unknownCode = 10

    /// Stands for `WalletSendService.prepareStandardSendForConfirmation`, which builds and signs without a prompt and
    /// without broadcasting. It hands out the real `PreparedStandardSend` whose broadcast is the scripted network edge
    /// and whose `checkSendable` throws `checkError`.
    private final class FakeStandardSend: CoreStandardSending {
        var prepareError: Error?
        /// What the prepared send's `checkSendable` throws (offline, the send slot, the signer).
        var checkError: Error?
        var broadcastOutcome: CoreTransactionBroadcastOutcome = .accepted(txid: String(repeating: "a1", count: 32))
        var fee = ExternalSendExecutorTests.coreFee
        /// Display order, as `PreparedStandardSend.txHash` holds it.
        var txHash = Data(repeating: 0xa1, count: 32)
        private(set) var prepareCalls: [(address: String, amount: UInt64)] = []
        private(set) var broadcasts = 0
        private(set) weak var lastPrepared: PreparedStandardSend?

        func prepareStandardSend(address: String, amount: UInt64) async throws -> PreparedStandardSend {
            prepareCalls.append((address, amount))
            if let prepareError { throw prepareError }
            let prepared = PreparedStandardSend(
                txData: Data([0x01]),
                txHash: txHash,
                fee: fee,
                address: address,
                amount: amount,
                ensureOnlineAction: {},
                checkSendableAction: { [unowned self] in if let checkError { throw checkError } },
                broadcastAction: { [unowned self] in
                    broadcasts += 1
                    return broadcastOutcome
                })
            lastPrepared = prepared
            return prepared
        }
    }

    /// Stands for the asset-lock calls of `ShieldedTransferCoordinator` (`performAssetLock`, `performFundPlatform`)
    /// and the identity top-up (`ManagedPlatformWallet.topUpIdentityWithFunding`).
    private final class FakeTwoStep: CoreTwoStepSending {
        struct Run {
            let route: SendRoute
            let destination: Destination
            let amount: UInt64
            let fee: UInt64
            let isMax: Bool
            var lockMinerFee: UInt64 = 0
            var paysCurrentIdentity = false
        }

        var result: CoreTwoStepResult = .completed
        /// Awaited before the run returns, so a test can hold the send in flight.
        var suspension: (() async -> Void)?
        private(set) var runs: [Run] = []
        private(set) var sawPreauthorized: [Bool] = []

        func run(
            route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64,
            lockMinerFeeDuffs: UInt64, isMax: Bool, paysCurrentIdentity: Bool
        ) async -> CoreTwoStepResult {
            runs.append(Run(route: route, destination: destination, amount: amount, fee: bindingFeeDuffs, isMax: isMax,
                            lockMinerFee: lockMinerFeeDuffs, paysCurrentIdentity: paysCurrentIdentity))
            sawPreauthorized.append(DWIdentityAuthorizer.isPreauthorized)
            await suspension?()
            return result
        }

        /// What `refusalBeforeSend` answers, one per call; none left (or nil) is no refusal.
        var refusalsBeforeSend: [Error?] = []
        /// Awaited inside `refusalBeforeSend` after the call is counted, to hold Confirm's Send in its checks.
        var refusalSuspension: (() async -> Void)?
        private(set) var refusalChecks = 0

        func refusalBeforeSend(
            route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64,
            lockMinerFeeDuffs: UInt64, isMax: Bool
        ) async -> Error? {
            refusalChecks += 1
            await refusalSuspension?()
            return refusalsBeforeSend.isEmpty ? nil : refusalsBeforeSend.removeFirst()
        }
    }

    /// Stands for the `ShieldedTransferCoordinator` calls the old Send / InternalTransfer make:
    /// `performShieldedTransfer`
    /// (:1618), `performWithdraw` (:1206), `performUnshield` (:1312), `performPlatformSend` (:1687),
    /// `performPlatformWithdraw` (:1561), `performShield(recipientRaw43:)` (:1109), and `performIdentityTopUpFromPool`
    /// for Shielded to an Identity ID, each read off the coordinator's `phase` / `lastFailure`.
    private final class FakeCreditsSend: ShieldedPlatformSending {
        struct Run {
            let route: SendRoute
            let destination: Destination
            let amount: UInt64
            let fee: UInt64
            /// The identity top-up seam has no Max flag; its runs keep false.
            var isMax = false
            var shieldedPlan: PlannedShieldedSpend?
            /// The credits of the SDK plan the seam was handed; nil without one.
            var planCredits: UInt64? { shieldedPlan?.amountCredits }
        }

        var result: CreditsSendResult = .completed
        /// Awaited inside `run` after the call is recorded, to hold a send in flight.
        var suspension: (() async -> Void)?
        private(set) var runs: [Run] = []
        private(set) var sawPreauthorized: [Bool] = []

        func run(
            route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
            shieldedPlan: PlannedShieldedSpend?
        ) async -> CreditsSendResult {
            runs.append(Run(
                route: route, destination: destination, amount: amount, fee: bindingFeeDuffs, isMax: isMax,
                shieldedPlan: shieldedPlan))
            await suspension?()
            sawPreauthorized.append(DWIdentityAuthorizer.isPreauthorized)
            return result
        }

        /// What `refusalBeforeSend` answers, one per call; none left (or nil) is no refusal.
        var refusalsBeforeSend: [Error?] = []
        /// Awaited inside `refusalBeforeSend` after the call is counted, to hold Confirm's Send in its checks.
        var refusalSuspension: (() async -> Void)?
        private(set) var refusalChecks = 0

        func refusalBeforeSend(
            route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
            shieldedPlan: PlannedShieldedSpend?
        ) async -> Error? {
            refusalChecks += 1
            await refusalSuspension?()
            return refusalsBeforeSend.isEmpty ? nil : refusalsBeforeSend.removeFirst()
        }
    }

    /// Stands for the identity top-up from Platform credits (`IdentityCreditsTopUp.fromPlatform`,
    /// `topUpIdentityFromAddresses`).
    private final class FakeIdentityTopUp: IdentityTopUpFromCreditsSending {
        var result: CreditsSendResult = .completed
        private(set) var runs: [FakeCreditsSend.Run] = []
        private(set) var sawPreauthorized: [Bool] = []

        private(set) var owners: [CreditSendDestinationOwner] = []

        func run(
            route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64,
            destinationOwner: CreditSendDestinationOwner
        ) async -> CreditsSendResult {
            owners.append(destinationOwner)
            runs.append(FakeCreditsSend.Run(
                route: route, destination: destination, amount: amount, fee: bindingFeeDuffs))
            sawPreauthorized.append(DWIdentityAuthorizer.isPreauthorized)
            return result
        }
    }

    /// Stands for the existing identity paths: `IdentityWithdrawViewModel.withdraw` (`withdrawCredits`,
    /// ManagedPlatformWallet.swift:3959) for Core, `transferCreditsToAddresses` (:3893) for a Platform address and
    /// `transferCredits` (:3857) for an Identity ID, signed by `KeychainSigner` (IdentityWithdrawViewModel.swift:153).
    private final class FakeIdentityCredits: IdentityCreditsSending {
        struct Run {
            let route: SendRoute
            let destination: Destination
            let identityId: Data
            let amountCredits: UInt64
            let feeCredits: UInt64
            let isMax: Bool
        }

        var result: CreditsSendResult = .completed
        private(set) var runs: [Run] = []
        private(set) var sawPreauthorized: [Bool] = []

        private(set) var owners: [CreditSendDestinationOwner] = []

        func run(
            route: SendRoute, destination: Destination, identityId: Data, amountCredits: UInt64,
            bindingFeeCredits: UInt64, isMax: Bool, destinationOwner: CreditSendDestinationOwner
        ) async -> CreditsSendResult {
            owners.append(destinationOwner)
            runs.append(Run(
                route: route, destination: destination, identityId: identityId, amountCredits: amountCredits,
                feeCredits: bindingFeeCredits, isMax: isMax))
            sawPreauthorized.append(DWIdentityAuthorizer.isPreauthorized)
            return result
        }
    }

    /// Stands for the BIP70 send of a payment request: build and sign without a prompt and without broadcasting, then
    /// on send POST the Payment and broadcast. `sends` counts that POST + broadcast step; the real service reaches the
    /// network only inside it.
    @MainActor
    private final class FakePaymentRequestSend: CorePaymentRequestSending {
        var prepareError: Error?
        /// What the prepared send's `checkSendable` throws (the send slot, a stopping wallet, offline).
        var checkError: Error?
        var sendError: Error?
        var callbackURL: URL?
        var fee = ExternalSendExecutorTests.coreFee
        private(set) var prepareCalls: [BIP70ConfirmationBox] = []
        private(set) var sends = 0
        /// How often a prepared send gave its request's single-use claim back.
        private(set) var releases = 0
        private(set) weak var lastPrepared: PreparedPaymentRequestSend?

        func preparePaymentRequestSend(_ request: BIP70ConfirmationBox) async throws -> PreparedPaymentRequestSend {
            prepareCalls.append(request)
            if let prepareError { throw prepareError }
            let txidDisplay = Data(repeating: 0xb2, count: 32)
            let prepared = PreparedPaymentRequestSend(
                txidWire: Data(txidDisplay.reversed()),
                fee: fee,
                sendAction: { [unowned self] in
                    sends += 1
                    if let sendError { throw sendError }
                    return SendResult(
                        txidHexDisplay: String(repeating: "b2", count: 32), txHashDisplay: txidDisplay, fee: fee,
                        amount: request.amount, primaryAddress: ExternalSendExecutorTests.coreAddress,
                        ackMemo: "thanks", callbackURL: callbackURL)
                },
                release: { [unowned self] in releases += 1 },
                checkSendable: { [unowned self] in if let checkError { throw checkError } })
            lastPrepared = prepared
            return prepared
        }
    }

    private final class FakeFees: SendFeeEstimating {
        var estimate: SendFeeEstimate = .fee(ExternalSendExecutorTests.twoStepFee)
        private(set) var calls: [(route: SendRoute, amount: UInt64)] = []

        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate {
            calls.append((route, amount))
            return estimate
        }
    }

    /// Stands for `shieldedPlanSpend`: by default the exact credits asked for (a sweep: `sweepCredits`), at
    /// `twoStepFee` (in credits), less `coreFeeCredits` for the recipient; `answer` answers every plan instead.
    private final class FakeShieldedPlans: ShieldedSpendPlanning {
        /// Thrown by every plan when set, as `shieldedPlanSpend` throws it.
        var error: Error?
        /// Thrown by the plan of one amount when it answers one.
        var errorFor: ((ShieldedSpendAmount) -> Error?)?
        var feeCredits: UInt64 = ExternalSendExecutorTests.twoStepFee * 1000
        var coreFeeCredits: UInt64 = 0
        /// What a sweep plans now; nil is a sweep the SDK cannot plan.
        var sweepCredits: UInt64?
        /// The recipient's quote for a reserve, when set; otherwise the reserve less `coreFeeCredits`.
        var recipientOf: ((UInt64) -> UInt64)?
        /// Awaited inside `plan` after the call is recorded, to hold a preparation while planning.
        var suspension: (() async -> Void)?
        private(set) var calls: [(route: SendRoute, amount: ShieldedSpendAmount)] = []
        /// The withdrawal destination each plan was asked for, in order.
        private(set) var coreAddresses: [String?] = []

        func plan(route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?) async throws
            -> PlannedShieldedSpend {
            calls.append((route, amount))
            coreAddresses.append(toCoreAddress)
            await suspension?()
            if let error { throw error }
            if let error = errorFor?(amount) { throw error }
            let credits: UInt64
            switch amount {
            case .exact(let exact): credits = exact
            case .sweepAll:
                guard let sweepCredits else { throw PlatformWalletError.invalidParameter("no sweep") }
                credits = sweepCredits
            }
            return PlannedShieldedSpend(
                amountCredits: credits, recipientCredits: recipientOf?(credits) ?? credits - coreFeeCredits,
                feeCredits: feeCredits, totalDebitedCredits: credits + feeCredits, digest: Data([0x01]))
        }
    }

    private final class FakeBalances: ExternalSendBalanceReading {
        var spendable: UInt64? = 10_000_000
        private(set) var reads: [SendSource] = []

        func spendableBalance(of source: SendSource) async -> UInt64? {
            reads.append(source)
            return spendable
        }
    }

    /// Platform's report of an identity's credits at dispatch; by default the stored balance's default.
    private final class FakeIdentityNetworkBalance: IdentityNetworkBalanceReading {
        var credits: UInt64? = 10_000_000
        private(set) var reads: [Data] = []

        func networkBalanceCredits(identityId: Data) async -> UInt64? {
            reads.append(identityId)
            return credits
        }
    }

    /// The drain preview: by default the drain would pay exactly the default amount out of 10,000,000 duffs.
    private final class FakeDrainPreview: CoreDrainPreviewing {
        var preview: CoreDrainPreview? = CoreDrainPreview(
            candidateDuffs: 10_000_000, recipientDuffs: ExternalSendExecutorTests.amount)

        func drainPreview() async -> CoreDrainPreview? { preview }
    }

    /// The Platform funding step: by default it can pay anything.
    private final class FakePlatformSendFunding: PlatformSendFundingChecking {
        var withdrawal: SendFundingCheck = .fundable
        var identity: SendFundingCheck = .fundable
        var transfer: SendFundingCheck = .fundable
        /// What a whole-balance Platform to Core withdrawal pays now; nil reads as unreadable.
        var withdrawableMax: UInt64? = ExternalSendExecutorTests.amount
        private(set) var withdrawalAmounts: [UInt64] = []
        private(set) var identityAmounts: [UInt64] = []
        /// What a transfer Max sends now; nil reads as unreadable.
        var transferableMax: UInt64? = ExternalSendExecutorTests.amount
        /// The destinations and duffs a transfer was preflighted for, in order.
        private(set) var transferRequests: [String] = []

        /// `withdrawal` as the SDK's answer: fundable or not, with no reason or range; unknown is no answer.
        func withdrawalCheck(amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
            withdrawalAmounts.append(amountCredits / 1000)
            switch withdrawal {
            case .withdrawal(let check): return check
            case .notChecked, .fundable:
                return .answer(amountCredits, canWithdraw: true, feeCredits: ExternalSendExecutorTests.twoStepFee * 1000)
            case .notFundable, .aboveShieldedCeiling: return .answer(amountCredits, canWithdraw: false)
            case .unknown, .earlierPaymentPending: return nil
            }
        }

        func canFundIdentity(amountDuffs: UInt64) async -> SendFundingCheck {
            identityAmounts.append(amountDuffs)
            return identity
        }

        /// Runs while the Max probe is in flight, before it answers.
        var whileReadingWithdrawableMax: (() -> Void)?

        /// Replaces the probe's answer when set.
        var withdrawalProbe: PlatformWithdrawalMaxProbe?

        func withdrawalMaxProbe() async -> PlatformWithdrawalMaxProbe {
            whileReadingWithdrawableMax?()
            if let withdrawalProbe { return withdrawalProbe }
            guard let withdrawableMax else { return .failed }
            return .answered(.answer(withdrawableMax * 1000, canWithdraw: true, maxCredits: withdrawableMax * 1000))
        }

        func transferCheck(destination: String, amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
            transferRequests.append("\(destination) \(amountCredits / 1000)")
            switch transfer {
            case .withdrawal(let check): return check
            case .notChecked, .fundable: return .answer(amountCredits, canWithdraw: true, feeCredits: ExternalSendExecutorTests.twoStepFee * 1000)
            case .notFundable, .aboveShieldedCeiling: return .answer(amountCredits, canWithdraw: false)
            case .unknown, .earlierPaymentPending: return nil
            }
        }
        func transferMaxProbe(destination: String) async -> PlatformWithdrawalMaxProbe {
            transferableMax.map { .answered(.answer($0 * 1000, canWithdraw: true, maxCredits: $0 * 1000)) } ?? .failed
        }

        /// The SDK's shield preflight; nil reads as a preflight that threw. By default it can shield 10 DASH.
        var capacity: PlatformShieldCapacity? = .init(
            canShield: true, accountBalanceCredits: 1_000_000_000_000, usableBalanceCredits: 1_000_000_000_000,
            feeReserveCredits: 0, maxShieldableCredits: 1_000_000_000_000)
        func shieldCapacity() async -> PlatformShieldCapacity? { capacity }
        /// The most one Shielded transition can carry, in credits; nil while the notes cannot price one.
        var shieldedCeiling: UInt64? = .max
        func shieldedSpendCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind) async -> UInt64? { shieldedCeiling }
        /// What the app's records say of earlier Shielded spends.
        var spendWaiting = ShieldedSpendWaiting.clear
        func shieldedSpendWaiting() async -> ShieldedSpendWaiting { spendWaiting }
    }

    private final class FakeFundingCandidates: PlatformFundingCandidatesReading {
        var candidates: [PlatformPaymentIdentityFundingPolicy.Candidate]?

        func fundingCandidates() async -> [PlatformPaymentIdentityFundingPolicy.Candidate]? { candidates }
    }

    private final class FakePrompt: SendAuthenticationPrompting {
        var didAuthenticate = false
        var results: [AuthenticationService.AuthOutcome] = []
        private(set) var spendAmounts: [UInt64?] = []
        /// Runs while the prompt is up.
        var whileUp: (() -> Void)?

        func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome {
            spendAmounts.append(spendAmount)
            whileUp?()
            return results.isEmpty ? .authenticated(usedBiometrics: false) : results.removeFirst()
        }
    }

    /// The private address the wallet holds for `contact`.
    private final class FakeContactAddresses: ContactRequestAddressReading {
        var held = ContactPrivateAddress.address(ExternalSendExecutorTests.contactRaw43)

        func privateAddress(of contactId: Data) -> ContactPrivateAddress {
            contactId == ExternalSendExecutorTests.contact.identityId ? held : .notKnown
        }
    }

    private static let contact = ContactTarget(identityId: Data(repeating: 0xB0, count: 32), username: "bob", name: "Bob")
    private static let contactRaw43 = Data(repeating: 0x07, count: 43)

    private let contactAddresses = FakeContactAddresses()
    private var keyExchangeRead: KeyExchangeRead? = .complete

    private let standard = FakeStandardSend()
    private let paymentRequest = FakePaymentRequestSend()
    private let twoStep = FakeTwoStep()
    private let credits = FakeCreditsSend()
    private let identityTopUp = FakeIdentityTopUp()
    private let identityCredits = FakeIdentityCredits()
    private let fees = FakeFees()
    private let balances = FakeBalances()
    private let identityNetwork = FakeIdentityNetworkBalance()
    private let drainPreview = FakeDrainPreview()
    private let platformFunding = FakePlatformSendFunding()
    private let prompt = FakePrompt()
    private var logged: [SendOutcome] = []
    private var loggedLines: [String] = []
    private var restoreSyncBlocks = false
    private var isOffline = false
    /// The protocol version the network proved; nil while unknown.
    private var protocolVersion: UInt32?
    /// The lock miner fee `AssetLockFeeQuote` gives; nil uses the fee estimate's miner fee.
    private var lockFeeQuote: UInt64?
    /// `AssetLockFeeQuote`'s answer when it is not a price.
    private var lockQuoteAnswer: AssetLockFeeQuote.Answer?
    /// A Core lock's Max ceiling over the coins; `maxLockAnswer` answers instead when set.
    private var maxLockFee: UInt64 = 1_500
    private var maxLockAnswer: AssetLockFeeQuote.MaxAnswer?
    private var context = ExternalSendContext(walletId: Data([1]), network: .testnet)
    private let shieldedPlans = FakeShieldedPlans()
    /// The published Shielded balance while an earlier spend confirms; nil when none waits.
    private var shieldedWaiting = ShieldedSpendWaiting.clear
    /// The sweep at Continue is `shieldedPlans.sweepCredits` as the test set it, not the Max asked for.
    private var sweepMoved = false
    private var newDrainOffered = true
    private static let identityA = Data(repeating: 0xA1, count: 32)
    private var currentIdentityId: Data? = identityA
    private var identityContextReady = true
    /// The Current identity's snapshot is still loading: with no identity named yet, not known yet.
    private var identityLoading = false
    /// What the Core asset-lock routes' own refusal answers (`LiveCoreTwoStepSend.lockRefusal`), one per call; none
    /// left (or nil) is no refusal.
    private var lockRefusals: [Error?] = []

    private func makeExecutor(
        slowNetworkDelay: Duration = .seconds(20), paymentNetwork: PaymentNetwork = .testnet,
        preflightDeadline: Duration = .seconds(30)
    ) -> ExternalSendExecutor {
        ExternalSendExecutor(
            standardSend: standard,
            paymentRequestSend: paymentRequest,
            twoStep: twoStep,
            creditsSend: credits,
            identityTopUp: identityTopUp,
            identityCredits: identityCredits,
            fees: fees,
            balances: balances,
            identityNetworkBalance: identityNetwork,
            drainPreview: drainPreview,
            platformFunding: platformFunding,
            shieldedPlans: shieldedPlans,
            shieldedSpendWaiting: { [unowned self] in shieldedWaiting },
            isNewDrainOffered: { [unowned self] in newDrainOffered },
            prompt: prompt,
            isBlockedByInitialRestoreSync: { [unowned self] in restoreSyncBlocks },
            currentContext: { [unowned self] in context },
            currentIdentityId: { [unowned self] in currentIdentityId },
            topUpIdentityRead: { [unowned self] in
                DWCurrentUserIdentityInfo.knownCurrentIdentity(
                    contextReady: identityContextReady, isLoading: identityLoading, identityId: currentIdentityId)
            },
            logOutcome: { [unowned self] in logged.append($0); loggedLines.append($1) },
            slowNetworkDelay: slowNetworkDelay,
            paymentNetwork: { paymentNetwork },
            lockQuote: { [unowned self] _ in
                if let lockQuoteAnswer { return lockQuoteAnswer }
                if let lockFeeQuote { return .priced(feeDuffs: lockFeeQuote) }
                if case .fee(_, let minerFee) = fees.estimate { return .priced(feeDuffs: minerFee) }
                return .unreadable
            },
            maxLock: { [unowned self] platformFee in
                if let maxLockAnswer { return maxLockAnswer }
                guard let spendable = balances.spendable, spendable > platformFee + maxLockFee else { return .cannotCover }
                return .max(amountDuffs: spendable - platformFee - maxLockFee, feeDuffs: maxLockFee)
            },
            assetLockRefusal: { [unowned self] _, _, _, _ in lockRefusals.isEmpty ? nil : lockRefusals.removeFirst() },
            ensureOnline: { [unowned self] in if isOffline { throw walletSendError(offlineCode) } },
            verifiedProtocolVersion: { [unowned self] in protocolVersion },
            contactAddresses: contactAddresses,
            keyExchangeRead: { [unowned self] in keyExchangeRead },
            preflightDeadline: preflightDeadline)
    }

    private func destination(for route: SendRoute) -> Destination {
        switch route {
        case .shieldedToContact:
            let address = Bech32m.shieldedDisplayAddress(raw43: Self.contactRaw43, mainnet: WalletEnvironment.isMainnet)
            return Destination(type: .dashPayContact(Self.contact), text: address ?? "")
        case .coreToShielded, .shieldedToShielded, .platformToShielded:
            return Destination(type: .shieldedAddress, text: "dash1-shielded-recipient")
        case .coreToPlatform, .shieldedToPlatform, .platformToPlatform, .identityToPlatform:
            return Destination(type: .platformAddress, text: "dash1-platform-recipient")
        case .coreToIdentity, .shieldedToIdentity, .platformToIdentity, .identityToIdentity:
            return Destination(type: .identityID, text: "identity-id-recipient")
        default:
            return Destination(type: .coreAddress, text: Self.coreAddress)
        }
    }

    /// The Max Send plans for a Core lock to an identity or a Platform address on the fakes as they are (`maxLock`):
    /// only that very Max is prepared.
    private func plannedLockMax() -> UInt64 {
        if case let .max(amount, _)? = maxLockAnswer { return amount }
        guard case let .fee(fee, minerFee) = fees.estimate, let spendable = balances.spendable,
              spendable > fee - min(fee, minerFee) + maxLockFee else { return Self.amount }
        return spendable - (fee - min(fee, minerFee)) - maxLockFee
    }

    /// `amount`: nil is the test amount, and on a Core lock's Max the Max Send plans (`plannedLockMax`).
    private func prepare(
        _ executor: ExternalSendExecutor, _ route: SendRoute, amount: UInt64? = nil, isMax: Bool = false,
        sweepCredits: UInt64? = nil
    ) async throws -> PreparedExternalSend {
        let isLockMax = isMax && (route == .coreToIdentity || route == .coreToPlatform)
        let amount = amount ?? (isLockMax ? plannedLockMax() : Self.amount)
        // A Shielded Max carries its plan's credits, as Send hands them on.
        let isSweep = isMax && ExternalSendExecutor.shieldedFeeKind(route) != nil
        let credits = sweepCredits ?? (isSweep ? amount * 1000 : nil)
        // The SDK's sweep at Continue is that Max, unless a test moved it.
        if isSweep, !sweepMoved { shieldedPlans.sweepCredits = credits }
        return try await executor.prepare(
            route: route, destination: destination(for: route), amount: amount, isMax: isMax, sweepCredits: credits)
    }

    private func assertPrepareThrows(
        _ route: SendRoute, _ expected: ExternalSendError, amount: UInt64 = amount, isMax: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await prepare(makeExecutor(), route, amount: amount, isMax: isMax)
            XCTFail("expected \(expected) for \(route)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ExternalSendError, expected, "\(route)", file: file, line: line)
        }
    }

    /// Confirm's Send: the checks and the prompt (`authorize`), then the send, as `ConfirmViewModel.confirm` runs them.
    /// A refusal before the prompt is the send's outcome; a prompt that does not pass (or a send abandoned) leaves the
    /// send unauthorized, which `send` refuses.
    private func confirmSend(_ executor: ExternalSendExecutor, _ prepared: PreparedExternalSend) async -> SendOutcome {
        switch await executor.authorize(prepared) {
        case .refused(let outcome): return outcome
        case .authorized, .promptRefused, .abandoned: return await executor.send(prepared)
        }
    }

    private func assertAuthorized(
        _ executor: ExternalSendExecutor, _ prepared: PreparedExternalSend,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let authorization = await executor.authorize(prepared)
        guard case .authorized = authorization else {
            return XCTFail("expected authorized, got \(authorization)", file: file, line: line)
        }
    }

    /// `authorize` refused the send before its prompt with `reason`, and wrote exactly one outcome line for it.
    private func assertRefusedBeforeThePrompt(
        _ executor: ExternalSendExecutor, _ prepared: PreparedExternalSend, _ reason: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let asked = prompt.spendAmounts.count
        let lines = loggedLines.count
        let authorization = await executor.authorize(prepared)
        guard case .refused(let outcome) = authorization else {
            return XCTFail("expected refused(\(reason)), got \(authorization)", file: file, line: line)
        }
        XCTAssertTrue(isNotSent(outcome, reason), "\(outcome)", file: file, line: line)
        XCTAssertEqual(prompt.spendAmounts.count, asked, "no PIN for a send that cannot go out", file: file, line: line)
        XCTAssertEqual(loggedLines.count, lines + 1, "one outcome line", file: file, line: line)
    }

    // MARK: - A contact paid privately (ADR-0129)

    /// Each refusal of a contact payment, with what makes it true.
    private var contactRefusals: [(ContactPaymentRefusal, String, () -> Void)] {
        [
            (.addressChanged, "another address",
             { [unowned self] in contactAddresses.held = .address(Data(repeating: 0x08, count: 43)) }),
            (.noAddress, "none", { [unowned self] in contactAddresses.held = .none }),
            (.requestsNotRead, "the address cannot be read", { [unowned self] in contactAddresses.held = .notKnown }),
            (.requestsNotRead, "nothing read yet", { [unowned self] in keyExchangeRead = nil }),
            (.requestsNotRead, "some left", { [unowned self] in keyExchangeRead = .unsettled(.readAgain) }),
            (.requestsNotRead, "a locked device", { [unowned self] in keyExchangeRead = .keyUnavailable }),
            (.earlierPaymentConfirming, "a spend confirming", { [unowned self] in shieldedWaiting = .waiting(5_000) }),
            (.earlierPaymentConfirming, "earlier spends not known", { [unowned self] in shieldedWaiting = .unknown }),
        ]
    }

    private func makeContactPayable() {
        contactAddresses.held = .address(Self.contactRaw43)
        keyExchangeRead = .complete
        shieldedWaiting = .clear
    }

    func testAContactWhoCannotBePaidIsRefusedAtContinue() async {
        for (refusal, label, makeTrue) in contactRefusals {
            makeContactPayable()
            makeTrue()
            do {
                _ = try await prepare(makeExecutor(), .shieldedToContact)
                XCTFail("\(label): prepared")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, .refused(.contact(refusal)), label)
            }
        }
        XCTAssertTrue(shieldedPlans.calls.isEmpty, "refused before the payment is planned")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    func testAContactWhoCannotBePaidAnyMoreIsRefusedBeforeThePIN() async throws {
        for (refusal, _, makeTrue) in contactRefusals {
            makeContactPayable()
            let executor = makeExecutor()
            let prepared = try await prepare(executor, .shieldedToContact)
            makeTrue()
            await assertRefusedBeforeThePrompt(executor, prepared, "contact.\(refusal)")
        }
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// What changed while the PIN was asked for stops the send too.
    func testAContactWhoCannotBePaidAfterThePINIsNotPaid() async throws {
        for (refusal, label, makeTrue) in contactRefusals {
            makeContactPayable()
            let executor = makeExecutor()
            let prepared = try await prepare(executor, .shieldedToContact)
            prompt.whileUp = makeTrue
            let outcome = await confirmSend(executor, prepared)
            prompt.whileUp = nil
            XCTAssertTrue(isNotSent(outcome, "contact.\(refusal)"), "\(label): \(outcome)")
        }
        XCTAssertEqual(prompt.spendAmounts.count, contactRefusals.count)
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// The contacts are no reason to refuse any other payment.
    func testOnlyAContactPaymentReadsTheContactRequests() async throws {
        contactAddresses.held = .none
        keyExchangeRead = nil
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes where route != .shieldedToContact {
            let prepared = try await prepare(executor, route)
            let outcome = await confirmSend(executor, prepared)
            XCTAssertTrue(isSent(outcome), "\(route): \(outcome)")
        }
    }

    /// ADR-0093: a Max no longer confirmed is refused before Confirm's prompt, on Platform to Core and from an Identity.
    func testAMaxNoLongerConfirmedIsRefusedBeforeConfirmsPrompt() async throws {
        balances.spendable = Self.amount * 10
        let platform = makeExecutor()
        let platformMax = try await prepare(platform, .platformToCore, isMax: true)
        platformFunding.withdrawalProbe = .failed
        await assertRefusedBeforeThePrompt(platform, platformMax, "balanceChanged")
        platformFunding.withdrawalProbe = nil

        guard case .amount(let max) = AmountRules.identityMax(
            balanceCredits: Self.identityBalance, feeCredits: Self.identityFee)
        else { return XCTFail("identity Max is available") }
        scriptIdentity()
        let identity = makeExecutor()
        let identityMax = try await prepare(identity, .identityToCore, amount: max, isMax: true)
        identityNetwork.credits = nil
        await assertRefusedBeforeThePrompt(identity, identityMax, "balanceChanged")
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    /// On every route of `routes`, a prompt of Confirm's Send cancelled or failed is `promptRefused` after Continue
    /// asked for nothing, with no outcome line, and `send` then refuses the send.
    private func assertARefusedPromptSendsNothing(
        _ routes: [SendRoute], amount: UInt64 = amount, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let executor = makeExecutor()
        for route in routes {
            for result in [AuthenticationService.AuthOutcome.cancelled, .failed] {
                let asked = prompt.spendAmounts.count
                let prepared: PreparedExternalSend
                do {
                    prepared = try await prepare(executor, route, amount: amount)
                } catch {
                    return XCTFail("\(route): \(error)", file: file, line: line)
                }
                XCTAssertEqual(prompt.spendAmounts.count, asked, "\(route): Continue asks for no PIN", file: file, line: line)
                prompt.results = [result]
                let lines = loggedLines.count
                let authorization = await executor.authorize(prepared)
                guard case .promptRefused = authorization else {
                    return XCTFail("\(route): expected promptRefused, got \(authorization)", file: file, line: line)
                }
                XCTAssertEqual(loggedLines.count, lines, "\(route): a refused prompt writes no line", file: file, line: line)
                let outcome = await executor.send(prepared)
                XCTAssertTrue(isNotSent(outcome, "failed"), "\(route): \(outcome)", file: file, line: line)
            }
        }
    }

    private func isNotSent(_ outcome: SendOutcome, _ reason: String) -> Bool {
        if case .notSent(let actual) = outcome { return actual.category == reason }
        return false
    }

    private func isInFlight(_ outcome: SendOutcome) -> Bool {
        if case .inFlight = outcome { return true }
        return false
    }

    private func isSent(_ outcome: SendOutcome) -> Bool {
        if case .sent = outcome { return true }
        return false
    }

    // MARK: - Core to Core: prepare (AC-01)

    func testCoreToCorePreparesTheExactSendWithItsBindingFeeAndDoesNotBroadcast() async throws {
        let prepared = try await prepare(makeExecutor(), .coreToCore)

        XCTAssertEqual(standard.prepareCalls.count, 1)
        XCTAssertEqual(standard.prepareCalls.first?.address, Self.coreAddress)
        XCTAssertEqual(standard.prepareCalls.first?.amount, Self.amount)
        XCTAssertEqual(prepared.route, .coreToCore)
        XCTAssertEqual(prepared.amount, Self.amount)
        XCTAssertEqual(prepared.fee, Self.coreFee, "Confirm shows the built transaction's fee")
        XCTAssertEqual(standard.broadcasts, 0, "prepare never broadcasts (ADR-0039)")
        XCTAssertTrue(fees.calls.isEmpty, "the Core to Core binding fee is the built transaction's, not a new estimate")
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(logged.isEmpty, "preparing is not an outcome")
    }

    func testCoreToCoreAsksForThePINOnlyOnConfirmsSendForTheWholeDebit() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "Continue asks for no PIN (ADR-0093)")

        await assertAuthorized(executor, prepared)

        XCTAssertEqual(prompt.spendAmounts, [Self.amount + Self.coreFee], "the amount plus the built fee")
        XCTAssertEqual(standard.broadcasts, 0, "the prompt sends nothing")
        let outcome0 = await executor.send(prepared)
        XCTAssertTrue(isSent(outcome0))
        XCTAssertEqual(standard.broadcasts, 1)
        XCTAssertEqual(prompt.spendAmounts.count, 1, "send asks nothing more")
    }

    // MARK: - Confirm's Send: the PIN for the whole debit (ADR-0093)

    /// Nothing leaves the wallet without the prompt of Confirm's Send: a send that was not authorized is refused, runs
    /// no seam, and a payment request gives its claim back.
    func testASendWithoutConfirmsPromptSendsNothing() async throws {
        let executor = makeExecutor()
        let core = try await prepare(executor, .coreToCore)
        let outcome1 = await executor.send(core)
        XCTAssertTrue(isNotSent(outcome1, "failed"))
        let request = try await prepareRequest(executor)
        let outcome2 = await executor.send(request)
        XCTAssertTrue(isNotSent(outcome2, "failed"))
        for route in twoStepRoutes + creditRoutes {
            let outcome3 = try await executor.send(prepare(executor, route))
            XCTAssertTrue(isNotSent(outcome3, "failed"), "\(route)")
        }

        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertEqual(paymentRequest.sends, 0)
        XCTAssertEqual(paymentRequest.releases, 1)
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// A cancelled prompt sends nothing and keeps the prepared send: the next Send asks again, once, and sends it.
    func testACancelledPromptKeepsThePreparedSendForTheNextSend() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        prompt.results = [.cancelled]
        let authorization = await executor.authorize(prepared)
        guard case .promptRefused = authorization else { return XCTFail("\(authorization)") }
        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertTrue(logged.isEmpty, "a cancelled prompt is not an outcome")

        let outcome4 = await confirmSend(executor, prepared)
        XCTAssertTrue(isSent(outcome4))
        XCTAssertEqual(prompt.spendAmounts.count, 2)
        XCTAssertEqual(standard.broadcasts, 1)
    }

    /// A second Send of a send that went out asks for no PIN, sends nothing and writes no second outcome line.
    func testASecondSendAsksNothingAndSendsNothing() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        let outcome5 = await confirmSend(executor, prepared)
        XCTAssertTrue(isSent(outcome5))

        let authorization = await executor.authorize(prepared)
        guard case .abandoned = authorization else { return XCTFail("a sent send was checked again: \(authorization)") }
        let outcome6 = await executor.send(prepared)
        XCTAssertTrue(isInFlight(outcome6), "fail closed, no Retry")
        XCTAssertEqual(prompt.spendAmounts.count, 1)
        XCTAssertEqual(standard.broadcasts, 1)
        XCTAssertEqual(loggedLines.count, 1, "one outcome line per send")
    }

    /// The refusals that need no PIN come before the prompt of Confirm's Send, in their own words: the wallet or the
    /// network changed, the Current identity changed, and a Core transaction's or a payment request's own checks.
    func testRefusalsFoundAtConfirmsSendComeBeforeThePrompt() async throws {
        let sendInFlightCode = 13
        let executor = makeExecutor()

        let switched = try await prepare(executor, .platformToCore)
        context = ExternalSendContext(walletId: Data([2]), network: .testnet)
        await assertRefusedBeforeThePrompt(executor, switched, "failed")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=contextChanged") == true, "\(loggedLines)")
        context = ExternalSendContext(walletId: Data([1]), network: .testnet)

        scriptIdentity()
        let identity = try await prepare(executor, .identityToCore, amount: Self.identityAmount)
        currentIdentityId = Data(repeating: 0xB2, count: 32)
        await assertRefusedBeforeThePrompt(executor, identity, "failed")
        currentIdentityId = Self.identityA

        let core = try await prepare(executor, .coreToCore)
        standard.checkError = walletSendError(offlineCode)
        await assertRefusedBeforeThePrompt(executor, core, "offline")
        standard.checkError = nil

        let request = try await prepareRequest(executor)
        paymentRequest.checkError = walletSendError(sendInFlightCode)
        await assertRefusedBeforeThePrompt(executor, request, "earlierPaymentPending")
        XCTAssertEqual(paymentRequest.releases, 1, "a refused request gives its claim back")

        XCTAssertTrue(prompt.spendAmounts.isEmpty, "no PIN for a send that cannot go out")
        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertEqual(paymentRequest.sends, 0)
    }


    // MARK: - Core to Core: cancel, failure, fee (AC-01b)

    func testCoreToCoreAuthenticationCancelledPreparesNothing() async {
        standard.prepareError = walletSendError(cancelledCode)

        await assertPrepareThrows(.coreToCore, .authenticationCancelled)
        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertNil(standard.lastPrepared)
        XCTAssertTrue(logged.isEmpty, "a cancel is not an outcome; it returns to Send")
    }

    func testCoreToCoreAuthenticationFailedPreparesNothing() async {
        standard.prepareError = walletSendError(failedCode)

        await assertPrepareThrows(.coreToCore, .authenticationFailed)
        XCTAssertNil(standard.lastPrepared)
    }

    func testCoreToCoreBuildFailureBlocksConfirmWithFeeUnavailable() async {
        standard.prepareError = walletSendError(99)
        await assertPrepareThrows(.coreToCore, .feeUnavailable)
        XCTAssertEqual(standard.broadcasts, 0)
    }

    /// A standard send's preparation failure, read once (`preparationError`): the refusals that need no PIN keep their
    /// reason (offline, another send in the one send slot, a stopping wallet, another wallet or network active), Send's
    /// own states pass as they are, and a reading in doubt is the fee failure.
    func testCoreToCoreRefusalsBeforeThePINKeepTheirReason() async {
        let sendInFlightCode = 13, walletStoppingCode = 14
        let cases: [(Error, ExternalSendError)] = [
            (walletSendError(offlineCode), .refused(.offline)),
            (walletSendError(sendInFlightCode), .refused(.earlierPaymentPending)),
            (walletSendError(walletStoppingCode), .refused(.failed)),
            (SwiftDashSDKTransactionSender.SendError.signerChanged, .refused(.failed)),
            // Send's own states pass as they are.
            (ExternalSendError.authenticationCancelled, .authenticationCancelled),
            (ExternalSendError.balanceNotEnough, .balanceNotEnough),
            // A reading in doubt is the fee failure: nothing is broadcast while preparing.
            (walletSendError(10), .feeUnavailable),
            (BIP70Error.failedAfterAcknowledgement(txHashDisplay: Data(), reason: "r"), .feeUnavailable),
        ]
        for (error, expected) in cases {
            standard.prepareError = error
            await assertPrepareThrows(.coreToCore, expected)
        }
        XCTAssertEqual(standard.broadcasts, 0)
    }

    func testCoreToCoreRetryAfterFeeUnavailablePreparesAgain() async throws {
        let executor = makeExecutor()
        standard.prepareError = walletSendError(99)
        do {
            _ = try await prepare(executor, .coreToCore)
            XCTFail("expected feeUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .feeUnavailable)
        }

        standard.prepareError = nil
        let prepared = try await prepare(executor, .coreToCore)

        XCTAssertEqual(standard.prepareCalls.count, 2, "Try again is a new prepare")
        XCTAssertEqual(prepared.fee, Self.coreFee)
    }

    // MARK: - Core to Core: the binding fee against the balance (ADR-0039)

    func testCoreToCoreBindingFeeNoLongerFittingDiscardsThePreparedSend() async {
        balances.spendable = Self.amount + Self.coreFee - 1

        await assertPrepareThrows(.coreToCore, .balanceNotEnough)

        XCTAssertEqual(balances.reads, [.core])
        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertNil(standard.lastPrepared, "the prepared send is discarded, releasing its inputs")
    }

    func testCoreToCoreBindingFeeExactlyFittingTheBalancePrepares() async throws {
        balances.spendable = Self.amount + Self.coreFee

        let prepared = try await prepare(makeExecutor(), .coreToCore)

        XCTAssertEqual(prepared.fee, Self.coreFee)
    }

    func testCoreToCoreUnreadableBalanceBlocksConfirmAndReleasesThePreparedSend() async {
        balances.spendable = nil

        await assertPrepareThrows(.coreToCore, .balanceUnavailable)

        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertNil(standard.lastPrepared, "the prepared send is released")
    }

    // MARK: - Core to Core: send and outcomes (AC-01, AC-19)

    func testCoreToCoreSendBroadcastsOnceOnConfirmAndReportsSent() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        XCTAssertEqual(standard.broadcasts, 0)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isSent(outcome), "\(outcome)")
        XCTAssertEqual(standard.broadcasts, 1)
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(isSent(logged[0]))
    }

    func testCoreToCoreRejectedBroadcastIsNotSentRejected() async throws {
        standard.broadcastOutcome = .rejected(txid: "t", reason: "bad-txns")
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isNotSent(outcome, "rejected"), "\(outcome)")
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(isNotSent(logged[0], "rejected"))
    }

    func testCoreToCoreUnknownBroadcastIsInFlightWithoutRetry() async throws {
        standard.broadcastOutcome = .unknown(txid: "t", reason: "no acceptance signal")
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isInFlight(outcome), "\(outcome)")
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(isInFlight(logged[0]))
    }

    func testCoreToCoreDiscardBroadcastsNothingAndDropsThePreparedSend() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)

        executor.discard(prepared)

        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertTrue(logged.isEmpty, "Cancel on Confirm is not an outcome")
    }

    func testSendOnADiscardedCoreSendBroadcastsNothingAndIsNotSentFailed() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        executor.discard(prepared)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertEqual(standard.broadcasts, 0)
    }

    func testSendOnADiscardedTwoStepSendRunsNothingAndIsNotSentFailed() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let prepared = try await prepare(executor, route)
            executor.discard(prepared)

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isNotSent(outcome, "failed"), "\(route): \(outcome)")
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    // MARK: - A restored wallet's initial sync (AC-19)

    func testEveryCoreFundedRouteIsRefusedDuringTheInitialRestoreSyncBeforeAuthentication() async {
        restoreSyncBlocks = true
        for route in twoStepRoutes + [.coreToCore] {
            await assertPrepareThrows(route, .initialRestoreSync)
        }
        do {
            _ = try await prepareRequest(makeExecutor())
            XCTFail("a payment request must not prepare during the initial restore sync")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .initialRestoreSync)
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "nothing authenticates")
        XCTAssertTrue(standard.prepareCalls.isEmpty)
        XCTAssertTrue(paymentRequest.prepareCalls.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// Core → Core reaches the service's own restore-sync backstop when Send had not seen the sync state change; the
    /// refusal is reported as the restore sync, not as a fee that could not be read.
    func testCoreToCoreRefusalByTheServiceDuringTheInitialRestoreSyncIsReportedAsSuch() async {
        standard.prepareError = walletSendError(WalletSendService.ErrorCode.initialRestoreSync.rawValue)

        await assertPrepareThrows(.coreToCore, .initialRestoreSync)
        XCTAssertEqual(standard.broadcasts, 0)
    }

    func testRoutesFromOtherSourcesIgnoreTheInitialRestoreSync() async throws {
        restoreSyncBlocks = true
        _ = try await prepare(makeExecutor(), .platformToCore)
    }

    // MARK: - Core asset-lock routes: what the coordinator's call reports (AC-19)

    func testACompletedCoordinatorCallIsCompleted() {
        guard case .completed = LiveCoreTwoStepSend.result(phase: .success, lastFailure: nil, keptLock: nil) else {
            return XCTFail("expected completed")
        }
    }

    func testAnUnconfirmedCoordinatorCallIsUnconfirmed() {
        let result = LiveCoreTwoStepSend.result(
            phase: .submittedUnconfirmed, lastFailure: nil, keptLock: Self.heldLock)
        guard case .unconfirmed = result else { return XCTFail("expected unconfirmed, got \(result)") }
    }

    /// The coordinator's verdict decides a failure (`lastFailureSentNothing`): one it proved sent nothing before the
    /// lock call is a stop before the lock (not sent); one Rust classes not sent keeps its error (its words); one it
    /// could not prove is in progress (`PaymentMayHaveLeft`); a kept lock is reported as it is, the lock recorded.
    func testAFailureIsReadByTheCoordinatorsVerdict() {
        let failure = PlatformWalletError.transactionBroadcastUnconfirmed("unconfirmed")
        let early = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: failure, keptLock: nil,
                                               sentNothing: true, spendCalled: false)
        guard case .failed(let error, false) = early, error is TransferStoppedBeforeLock else {
            return XCTFail("expected a stop before the lock, got \(early)")
        }
        let kept = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: failure, keptLock: Self.heldLock,
                                              sentNothing: false, spendCalled: true)
        guard case .failed(let keptError, true) = kept, !(keptError is TransferStoppedBeforeLock) else {
            return XCTFail("a kept lock the wallet did not class lock held is reported as is, got \(kept)")
        }
        let late = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: failure, keptLock: nil,
                                              sentNothing: false, spendCalled: true)
        guard case .failed(let lateError, false) = late, lateError is PaymentMayHaveLeft,
              case .inFlight = SendOutcome(error: lateError) else {
            return XCTFail("a failure not proven to send nothing is in progress, got \(late)")
        }
        let classed = PlatformWalletError.walletOperation(
            "refused", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true))
        let notSent = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: classed, keptLock: nil,
                                                 sentNothing: true, spendCalled: true)
        guard case .failed(let notSentError, false) = notSent, notSentError is PlatformWalletError else {
            return XCTFail("a refusal Rust classes not sent keeps its error, got \(notSent)")
        }
    }

    /// A refusal another payment may have caused, before this attempt's spend call, sent nothing: an earlier payment
    /// is still being processed, and the send may go again (Roman, 2026-12-21). The coordinator reads it so for every
    /// screen; after the spend call, or with a lock of this payment held, it proves nothing (in progress).
    func testABlockedRefusalBeforeTheSpendCallIsAnEarlierPaymentPending() {
        typealias Coordinator = ShieldedTransferCoordinator
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        // Every blocking code, on every route, whatever the Shielded pool holds: an earlier payment, Retry.
        for blocked in [PlatformWalletError.shieldedTipPending("p", payment: notSent),
                        .walletOperation("fold", payment: notSent), .unknown("fold"), .shieldedTipPending("p")] {
            guard case Coordinator.CoordinatorError.shieldedSweepWaiting(nil)? = Coordinator.blockedBeforeSpend(
                Coordinator.CoordinatorError.transferFailed(blocked), spendCalled: false, lockHeld: false) else {
                return XCTFail("\(blocked)")
            }
            XCTAssertNil(Coordinator.blockedBeforeSpend(blocked, spendCalled: true, lockHeld: false), "after the call")
            XCTAssertNil(Coordinator.blockedBeforeSpend(blocked, spendCalled: false, lockHeld: true), "a lock held")
        }
        // The Shielded recovery codes say a recovery is to finish.
        for recovery in [PlatformWalletError.shieldedRecoveryCorrupted("r", payment: notSent),
                         .shieldedRecoveryKeysRequired("k", payment: notSent)] {
            let read = Coordinator.blockedBeforeSpend(recovery, spendCalled: false, lockHeld: false)
            XCTAssertEqual((read as? ShieldedSpendPlanRefused)?.reason, .needsRecovery, "\(recovery)")
        }
        // Classed by the wallet as a payment that may have left, or a lock it holds: it stays as it came, with its
        // class and outpoint, whatever its code.
        let lock = AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!
        for classed in [PlatformPaymentClass(delivery: .maybeSent, isRetryable: false),
                        PlatformPaymentClass(delivery: .lockHeld(lock), isRetryable: false)] {
            for blocked in [PlatformWalletError.privateContactRequestPending("p", payment: classed),
                            .shieldedTipPending("p", payment: classed), .walletOperation("fold", payment: classed)] {
                XCTAssertNil(Coordinator.blockedBeforeSpend(
                    Coordinator.CoordinatorError.transferFailed(blocked), spendCalled: false, lockHeld: false),
                    "\(blocked)")
            }
        }
        // …and the coordinator's own reading of it keeps the class too: before the spend call, a failure Rust classes
        // as maybe sent or a held lock proves nothing and allows no second payment.
        for classed in [PlatformPaymentClass(delivery: .maybeSent, isRetryable: false),
                        PlatformPaymentClass(delivery: .lockHeld(lock), isRetryable: false)] {
            let failure = PlatformWalletError.walletOperation("fold", payment: classed)
            XCTAssertFalse(Coordinator.failureProvesNothingSent(failure, spendCalled: false, lockHeld: false, proven: nil),
                           "\(classed.delivery as Any)")
            XCTAssertFalse(Coordinator.failureAllowsSendingAgain(
                failure, spendCalled: false, lockHeld: false, proven: nil, retryable: nil), "\(classed.delivery as Any)")
        }
        // A failure before the coordinator ran (the Max drain's own preview at send) is read the same way: Rust's class
        // keeps it in progress, an unclassified one sent nothing.
        for classed in [PlatformPaymentClass(delivery: .maybeSent, isRetryable: false),
                        PlatformPaymentClass(delivery: .lockHeld(lock), isRetryable: false)] {
            // As the preview re-read throws it (`previewAgain`): wrapped as unreadable.
            let failure = Coordinator.CoordinatorError.drainPreviewUnreadable(
                PlatformWalletError.walletOperation("preview", payment: classed))
            let read = LiveCoreTwoStepSend.verdictRead(
                failure, sentNothing: SpendFailureProof.sentNothing(failure, afterSpendCall: false))
            guard case .inFlight = SendOutcome(error: read) else {
                return XCTFail("\(classed.delivery as Any): \(SendOutcome(error: read))")
            }
        }
        // Readers of Rust's class see through the coordinator's read wrappers (`SpendFailureProof.rustClass`); readers
        // of the case keep the wrapper (`innermost`): a blocking refusal under it is not rewritten (issue C2), a held
        // lock under it is still the lock.
        guard case .inFlight = SendOutcome(error: Coordinator.CoordinatorError.drainPreviewUnreadable(
            PlatformWalletError.walletOperation("preview", payment: .maybeSent))) else {
            return XCTFail("a wrapped maybe-sent preview failure reads in progress")
        }
        XCTAssertTrue(isNotSent(SendOutcome(error: Coordinator.CoordinatorError.drainPreviewUnreadable(
            PlatformWalletError.coreInsufficientFunds("preview"))), "balanceChanged"))
        XCTAssertNil(Coordinator.blockedBeforeSpend(
            Coordinator.CoordinatorError.drainPreviewUnreadable(PlatformWalletError.shieldedTipPending("p", payment: notSent)),
            spendCalled: false, lockHeld: false))
        let wrappers: [(Error) -> Coordinator.CoordinatorError] = [
            Coordinator.CoordinatorError.drainPreviewUnreadable, Coordinator.CoordinatorError.platformShieldPreflightFailed,
        ]
        for wrapper in wrappers {
            let lockHeldUnder = wrapper(PlatformWalletError.walletOperation(
                "held", payment: PlatformPaymentClass(delivery: .lockHeld(lock), isRetryable: false)))
            XCTAssertNotNil(LiveCoreTwoStepSend.heldLock(classedBy: lockHeldUnder), "\(lockHeldUnder)")
            XCTAssertFalse(Coordinator.drainNotSentProvesNothingSent(
                wrapper(PlatformWalletError.walletOperation("maybe", payment: .maybeSent))))
            XCTAssertFalse(Coordinator.failureProvesNothingSent(lockHeldUnder, spendCalled: false, lockHeld: false,
                                                                proven: nil))
            guard case .inFlight = SendOutcome(error: wrapper(
                PlatformWalletError.walletOperation("maybe", payment: .maybeSent))) else {
                return XCTFail("a wrapped maybe-sent failure reads in progress")
            }
            // The case readers keep the wrapper: a too-many-inputs read is not a refusal to combine coins.
            let tooMany = wrapper(PlatformWalletError.assetLockTooManyInputs("n", payment: notSent))
            XCTAssertFalse(AssetLockInputLimit.isTooManyInputs(tooMany), "\(tooMany)")
        }
        let unclassified = PlatformWalletError.coreInsufficientFunds("preview")
        let read = LiveCoreTwoStepSend.verdictRead(
            unclassified, sentNothing: SpendFailureProof.sentNothing(unclassified, afterSpendCall: false))
        XCTAssertTrue(isNotSent(SendOutcome(error: read), "failed"), "\(SendOutcome(error: read))")
        // Not a blocking code: it stays as it came.
        XCTAssertNil(Coordinator.blockedBeforeSpend(PlatformWalletError.walletOperation(
            "own", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)), spendCalled: false, lockHeld: false))
        XCTAssertNil(Coordinator.blockedBeforeSpend(
            PlatformWalletError.coreInsufficientFunds("short", payment: notSent), spendCalled: false, lockHeld: false))
        let pending = LiveCoreTwoStepSend.verdictRead(Coordinator.CoordinatorError.shieldedSweepWaiting(nil), sentNothing: true)
        XCTAssertTrue(isNotSent(SendOutcome(error: pending), "earlierPaymentPending"), "\(SendOutcome(error: pending))")
    }

    /// A Core payment to someone else's identity or Platform address holds its money in the lock only when the wallet
    /// classes the failure lock held at the outpoint the SDK reported as built; the held lock resumes as the route's
    /// own type. Any other failure reads as the route's other failures do.
    func testACorePaymentToSomeoneElseIsLockHeldOnlyAtTheLockItBuilt() throws {
        let built = try XCTUnwrap(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0x31, count: 32) + Data([1, 0, 0, 0])))
        let other = try XCTUnwrap(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0x32, count: 32) + Data([1, 0, 0, 0])))
        func held(at outPoint: AssetLockBuiltOutPoint) -> Error {
            PlatformWalletError.walletOperation(
                "held", payment: PlatformPaymentClass(delivery: .lockHeld(outPoint), isRetryable: false))
        }
        for type in [LiveCoreTwoStepSend.unboundIdentityTopUpFundingType, LiveCoreTwoStepSend.platformAddressFundingType] {
            guard case let .lockHeld(lock, _)? = LiveCoreTwoStepSend.externalLockHeld(
                after: held(at: built), built: built, fundingTypeRaw: type) else {
                return XCTFail("type \(type): the lock it built is held")
            }
            XCTAssertEqual(lock, HeldAssetLock(fundingTypeRaw: type, txidWire: built.txid, vout: built.vout))
            XCTAssertNil(LiveCoreTwoStepSend.externalLockHeld(after: held(at: other), built: built, fundingTypeRaw: type),
                         "a lock this send did not build is not its own")
            XCTAssertNil(LiveCoreTwoStepSend.externalLockHeld(after: held(at: built), built: nil, fundingTypeRaw: type),
                         "no lock reported as built")
            XCTAssertNil(LiveCoreTwoStepSend.externalLockHeld(
                after: PlatformWalletError.walletOperation("maybe", payment: .maybeSent), built: built,
                fundingTypeRaw: type), "a maybe-sent failure is not a held lock")
        }
        XCTAssertEqual(LiveCoreTwoStepSend.unboundIdentityTopUpFundingType, 2)
        XCTAssertEqual(LiveCoreTwoStepSend.platformAddressFundingType, 4)
    }

    /// The identity top-up from credits: the wallet that changed is raised before any SDK call (not sent).
    func testAnIdentityTopUpFromCreditsReadsItsOwnErrors() {
        XCTAssertTrue(isNotSent(SendOutcome(error: IdentityTopUpViewModel.TopUpError.walletChanged), "failed"))
    }

    /// A Platform transfer or withdrawal is held to the fee Confirm showed. A withdrawal's shown fee also holds the
    /// Core fee, which is no part of the Platform fee; a shown fee that leaves nothing gives no limit, so the
    /// coordinator refuses the spend.
    func testAPlatformSpendIsHeldToTheFeeConfirmShowed() {
        func limit(_ route: SendRoute, _ duffs: UInt64) -> UInt64? {
            LiveShieldedPlatformSend.platformFeeLimitCredits(route: route, bindingFeeDuffs: duffs)
        }
        let creditsPerDuff = PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        let coreFeeDuffs = WithdrawalCoreFee.feeCredits / creditsPerDuff
        XCTAssertEqual(limit(.platformToPlatform, 100_000), 100_000 * creditsPerDuff)
        XCTAssertEqual(limit(.platformToShielded, 100_000), 100_000 * creditsPerDuff)
        XCTAssertEqual(limit(.platformToCore, 400_000 + coreFeeDuffs), 400_000 * creditsPerDuff)
        XCTAssertNil(limit(.platformToCore, coreFeeDuffs), "the Core fee alone")
        XCTAssertNil(limit(.platformToPlatform, 0))
        XCTAssertNil(limit(.platformToPlatform, .max), "overflow")
    }

    /// A typed Core to Shielded lock is confirmed with the miner fee `AssetLockFeeQuote` gives for that lock (the
    /// amount plus the pool fee) from the final coins, the ceiling the SDK holds the build to; without a quote (the
    /// coins cannot cover the lock) it is not prepared.
    /// The lock a Core payment to someone else builds is claimed in the registry and recorded as external the moment
    /// the SDK reports it: no resume (details, Send, the recovery list) can claim it while the send runs. The claim ends
    /// when the route returns; the record stays for every later resume.
    @MainActor
    func testALockToSomeoneElseIsClaimedWhileItsSendRunsAndRecordedAsExternal() throws {
        let registry = ShieldedAssetLocksInFlight()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "external-locks-\(UUID().uuidString)"))
        let records = ExternalAssetLockRecords(defaults: defaults)
        let walletId = Data(repeating: 5, count: 32)
        let claim = LiveCoreTwoStepSend.BuiltLockClaim(walletId: walletId, registry: registry, records: records)
        let built = try XCTUnwrap(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0x41, count: 32) + Data([0, 0, 0, 0])))
        let key = ShieldedAssetLocksInFlight.OutPoint(txidWire: built.txid, vout: built.vout)
        claim.finish(consumed: false) // nothing built yet: nothing to end
        claim.handler(built)
        XCTAssertTrue(registry.contains(key, drainOperation: nil))
        XCTAssertEqual(registry.admitResume(key, drainOperation: nil), .claimedElsewhere)
        XCTAssertTrue(records.contains(walletId: walletId, txidWire: built.txid, vout: built.vout))
        claim.finish(consumed: false)
        XCTAssertFalse(registry.contains(key, drainOperation: nil))
        XCTAssertTrue(records.contains(walletId: walletId, txidWire: built.txid, vout: built.vout))
        XCTAssertFalse(records.contains(walletId: Data(repeating: 6, count: 32), txidWire: built.txid, vout: built.vout))
        records.resetForWipe()
        XCTAssertFalse(records.contains(walletId: walletId, txidWire: built.txid, vout: built.vout), "a full wipe clears it")
    }

    /// The claim ends once: a lock its call consumed reads consumed before the claim goes, as the coordinator ends a
    /// successful build, so no surface offers to finish it in between; a failed one only drops the claim.
    @MainActor
    func testALockToSomeoneElseReadsConsumedBeforeItsClaimGoesOnSuccessOnly() throws {
        let txidWire = Data(repeating: 0x42, count: 32)
        let txidHex = Transaction.displayHex(txidWire).lowercased()
        let built = try XCTUnwrap(AssetLockBuiltOutPoint(rawBytes: txidWire + Data([0, 0, 0, 0])))
        let pending = ShieldedTxLookup.ShieldedLockInfo(
            amountDuffs: 1_000, statusRaw: 2, vout: 0, fundingTypeRaw: 4, walletId: Data(repeating: 5, count: 32),
            drainOperation: nil)
        for consumed in [true, false] {
            let registry = ShieldedAssetLocksInFlight()
            let lookup = ShieldedTxLookup()
            lookup.store([txidHex: pending])
            let records = ExternalAssetLockRecords(
                defaults: try XCTUnwrap(UserDefaults(suiteName: "external-locks-\(UUID().uuidString)")))
            let claim = LiveCoreTwoStepSend.BuiltLockClaim(
                walletId: Data(repeating: 5, count: 32), registry: registry, records: records, lookup: lookup)
            claim.handler(built)
            claim.finish(consumed: consumed)
            XCTAssertFalse(registry.contains(.init(txidWire: txidWire, vout: 0), drainOperation: nil))
            XCTAssertEqual(lookup.platformFundingInfo(forTxidHex: txidHex)?.statusRaw, consumed ? 4 : 2)
        }
    }

    /// A Core payment to a Platform address below Platform's minimum output is refused by Confirm's Send before the
    /// prompt, before the lock is built, and reads not sent.
    func testACoreToPlatformAmountBelowTheMinimumOutputBuildsNoLock() async throws {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        let executor = makeExecutor()
        await assertRefusedBeforeThePrompt(
            executor, try await prepare(executor, .coreToPlatform, amount: 499), "belowMinimum")
        XCTAssertTrue(twoStep.runs.isEmpty, "no lock is built")
        _ = await confirmSend(executor, try await prepare(executor, .coreToPlatform, amount: 500))
        XCTAssertEqual(twoStep.runs.count, 1, "the minimum itself goes")
    }

    /// Platform's minimum output that cannot be read lets no Core payment to a Platform address through: preparation
    /// is a fee that cannot be read (Try again), and Confirm's Send refuses before the prompt and builds no lock.
    func testACoreToPlatformPaymentWithoutAReadableMinimumBuildsNoLock() async throws {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToPlatform)
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        do {
            _ = try await prepare(makeExecutor(), .coreToPlatform)
            XCTFail("prepared without a minimum")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .feeUnavailable)
        }
        await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=minimumOutputUnreadable") == true, "\(loggedLines)")
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "no prompt opens")
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// The minimum read again by `send` after the prompt: one that became unreadable while the prompt was up still
    /// builds no lock.
    func testACoreToPlatformMinimumUnreadableAfterThePromptBuildsNoLock() async throws {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToPlatform)
        await assertAuthorized(executor, prepared)
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        let outcome = await executor.send(prepared)
        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=minimumOutputUnreadable") == true, "\(loggedLines)")
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// The app's record of a Shielded → identity send: written only when the identity is proven someone else's (the
    /// screen said so, or the store holds it under another wallet); an own identity or an owner that cannot be told
    /// writes nothing.
    @MainActor
    func testAShieldedPaymentIsRecordedOnlyToAnIdentityProvenSomeoneElses() throws {
        let suite = "ShieldedIdentityPayments-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let records = ExternalAssetLockRecords(defaults: defaults)
        let walletId = Data(repeating: 1, count: 32)
        let stranger = Data(repeating: 7, count: 32)
        let unknown = Data(repeating: 6, count: 32)
        let foreign = Data(repeating: 5, count: 32)
        let own = Data(repeating: 8, count: 32)
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let otherWallet = PersistentWallet(walletId: Data(repeating: 2, count: 32))
        container.mainContext.insert(otherWallet)
        let foreignIdentity = PersistentIdentity(identityId: foreign, network: .testnet)
        foreignIdentity.wallet = otherWallet
        container.mainContext.insert(foreignIdentity)
        try container.mainContext.save()
        let destination = { (id: Data) in Destination(type: .identityID, text: ScriptAddressCodec.base58Encode(id)) }
        for (id, owner) in [(stranger, CreditSendDestinationOwner.someoneElse), (own, .spendingWallet(walletId)),
                            (unknown, .unknownToSite), (foreign, .unknownToSite)] {
            ExternalSendExecutor.recordShieldedIdentityPayment(
                destination: destination(id), walletId: walletId, destinationOwner: owner,
                modelContainer: container, records: records)
        }
        XCTAssertTrue(records.paidIdentityAsSomeoneElse(walletId: walletId, identityId: stranger))
        XCTAssertTrue(records.paidIdentityAsSomeoneElse(walletId: walletId, identityId: foreign), "another wallet's row")
        XCTAssertFalse(records.paidIdentityAsSomeoneElse(walletId: walletId, identityId: own))
        XCTAssertFalse(records.paidIdentityAsSomeoneElse(walletId: walletId, identityId: unknown), "unknown owner")
        XCTAssertFalse(records.paidIdentityAsSomeoneElse(walletId: Data(repeating: 2, count: 32), identityId: stranger))
        records.resetForWipe()
        XCTAssertFalse(records.paidIdentityAsSomeoneElse(walletId: walletId, identityId: stranger), "the full wipe")
    }

    /// The app's own refusal raised before its SDK call proves nothing was sent, wherever it is read: a Core lock
    /// route reads it as Send failed, never as a lock that may exist. One raised by a signer inside the call does not.
    func testAnAppRefusalBeforeTheSDKCallIsNeverInFlight() {
        typealias SendError = PlatformAddressSyncCoordinator.SendError
        for refusal in [SendError.coordinatorNotReady, .noPlatformReceiveAddress, .addressesUnreadable, .invalidAmount,
                        .recordedRecipientsUnreadable, .externalLockWithoutRecipients] {
            XCTAssertTrue(SpendFailureProof.sentNothing(refusal, afterSpendCall: true), "\(refusal)")
            XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(after: refusal), "\(refusal)")
        }
        XCTAssertFalse(SpendFailureProof.sentNothing(SendError.mnemonicUnavailable, afterSpendCall: true))
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: SendError.keyDecodeFailed("x")))
    }

    /// One consumer per lock: an identity top-up resume holds the lock's claim while it runs, so a second resume of
    /// the same lock (Send's Finish, the details' Retry, Sync Info's recover-all) is refused as in progress.
    @MainActor
    func testAnIdentityTopUpResumeHoldsTheLocksClaim() async throws {
        let registry = ShieldedAssetLocksInFlight()
        let txid = Data(repeating: 0x51, count: 32)
        let key = ShieldedAssetLocksInFlight.OutPoint(txidWire: txid, vout: 0)
        let held = try await AssetLockRecoveryService.claimingLock(txidWire: txid, vout: 0, registry: registry) { () async throws -> Bool in
            XCTAssertTrue(registry.contains(key, drainOperation: nil))
            do {
                _ = try await AssetLockRecoveryService.claimingLock(txidWire: txid, vout: 0, registry: registry) { true }
                return false
            } catch AssetLockRecoveryService.RecoveryError.inProgress {
                return true
            }
        }
        XCTAssertTrue(held, "a second resume is refused while the first runs")
        XCTAssertFalse(registry.contains(key, drainOperation: nil), "the claim ends with the resume")
    }

    /// A Core → Platform resume never pays a recipient the lock was not built for: recorded recipients are paid; a read
    /// that could not be made, or a lock known to pay someone else that records none, is refused before anything is
    /// sent; only a lock nothing marks as external is an own funding.
    func testACoreToPlatformResumePaysOnlyTheRecipientsTheLockWasBuiltFor() throws {
        typealias Coordinator = PlatformAddressSyncCoordinator
        XCTAssertEqual(try Coordinator.fundResumeTarget(recorded: .recorded, knownExternal: false), .recordedRecipients)
        XCTAssertEqual(try Coordinator.fundResumeTarget(recorded: .recorded, knownExternal: true), .recordedRecipients)
        XCTAssertEqual(try Coordinator.fundResumeTarget(recorded: .none, knownExternal: false), .ownAddresses)
        for (recorded, known) in [(.unreadable, false), (.unreadable, true), (.none, true)]
            as [(Coordinator.RecordedRecipients, Bool)] {
            XCTAssertThrowsError(try Coordinator.fundResumeTarget(recorded: recorded, knownExternal: known)) { error in
                guard let refusal = error as? Coordinator.SendError else { return XCTFail("\(error)") }
                XCTAssertTrue(refusal.isRaisedBeforeItsSDKCall, "nothing was sent")
                XCTAssertTrue(isNotSent(SendOutcome(error: refusal), "failed"), "\(refusal)")
            }
        }
    }

    /// The wallet's answer about a lock's recipients keeps what cannot be read apart from a lock that records none: a
    /// throw, or the SDK's nil or empty answer while the lock's row records recipients (or cannot be read), is
    /// unreadable (the resume is refused with Try again), never "records none". Only a row that records none too
    /// records none, which is final for a lock marked external and an own funding otherwise.
    func testAnUnreadableRecipientsReadIsNeverRecordsNone() throws {
        struct ReadFailed: Error {}
        typealias Coordinator = PlatformAddressSyncCoordinator
        let paid = [PlatformAddressDestinationFunding(destination: .init(storageBytes: Data(count: 21)), credits: 1)]
        for row in [true, false, nil] as [Bool?] {
            XCTAssertEqual(Coordinator.recordedRecipients(rowRecordsRecipients: row) { throw ReadFailed() }, .unreadable)
            XCTAssertEqual(Coordinator.recordedRecipients(rowRecordsRecipients: row) { paid }, .recorded)
            for answer in [nil, []] as [[PlatformAddressDestinationFunding]?] {
                let read = Coordinator.recordedRecipients(rowRecordsRecipients: row) { answer }
                XCTAssertEqual(read, row == false ? .none : .unreadable, "\(String(describing: row))")
            }
        }
        // The SDK has no record while the row records recipients: not ready, never the final refusal.
        let notFound = Coordinator.recordedRecipients(rowRecordsRecipients: true) { nil }
        XCTAssertThrowsError(try Coordinator.fundResumeTarget(recorded: notFound, knownExternal: true)) { error in
            guard case .recordedRecipientsUnreadable? = error as? Coordinator.SendError else {
                return XCTFail("\(error)")
            }
            XCTAssertFalse(SendLockHeldViewModel.isFinal(AssetLockRecoveryService.RecoveryError.failed("x", underlying: error)))
        }
    }

    /// A typed lock to someone else's identity or Platform address is confirmed with its own miner fee quote too, and
    /// that fee is the ceiling the seam holds the lock to; a Max keeps the pool-sized estimate it was planned with,
    /// which is the ceiling then.
    func testACoreLockToSomeoneElseIsHeldToTheMinerFeeConfirmShowed() async throws {
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            fees.estimate = .fee(Self.twoStepFee + 500, assetLockMinerFee: 500)
            lockFeeQuote = 2_300
            let executor = makeExecutor()
            let typed = try await prepare(executor, route)
            XCTAssertEqual(typed.assetLockMinerFee, 2_300, "\(route)")
            XCTAssertEqual(typed.fee, Self.twoStepFee + 2_300, "\(route)")
            _ = await confirmSend(executor, typed)
            XCTAssertEqual(twoStep.runs.last?.lockMinerFee, 2_300, "\(route): the ceiling is the fee Confirm showed")
            XCTAssertFalse(ExternalSendExecutor.quotesItsLockMinerFee(route, isMax: true), "\(route)")
            XCTAssertTrue(ExternalSendExecutor.quotesItsLockMinerFee(route, isMax: false), "\(route)")

            // A Max: the lock's own ceiling over the coins (`AssetLockFeeQuote.maxLock`), shown on Confirm and passed
            // to the SDK; the pool estimate's miner fee is no part of it.
            let maxExecutor = makeExecutor()
            let max = try await prepare(maxExecutor, route, isMax: true)
            XCTAssertEqual(max.assetLockMinerFee, maxLockFee, "\(route)")
            XCTAssertEqual(max.fee, Self.twoStepFee + maxLockFee, "\(route)")
            _ = await confirmSend(maxExecutor, max)
            XCTAssertEqual(twoStep.runs.last?.lockMinerFee, maxLockFee, "\(route)")

            // Coins that turned non-final since Send planned the Max are still confirming; only a pool that cannot be
            // read is a fee that cannot be read.
            for (answer, expected) in [
                (AssetLockFeeQuote.MaxAnswer.coversOnceFinal(confirmingDuffs: 7, nothingUsableYet: true),
                 ExternalSendError.fundsStillConfirming(confirmingDuffs: 7, nothingUsableYet: true)),
                (.unreadable, .feeUnavailable)] {
                maxLockAnswer = answer
                do {
                    _ = try await prepare(makeExecutor(), route, isMax: true)
                    XCTFail("\(route) \(answer) was prepared")
                } catch {
                    XCTAssertEqual(error as? ExternalSendError, expected, "\(route) \(answer)")
                }
            }
            maxLockAnswer = nil
        }
    }

    /// A lock refused for a miner fee above the confirmed one sent nothing and carries the fee the SDK reported, as
    /// the coordinator's Core routes read it.
    @MainActor
    func testAFeeAboveTheCeilingIsNotSentAndKeepsTheReportedFee() {
        let refusal = PlatformWalletError.assetLockFeeAboveCeiling(
            feeDuffs: 3_100, maxFeeDuffs: 2_300,
            payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        guard case let .failed(error, recorded)? = LiveCoreTwoStepSend.feeAboveCeiling(after: refusal, lockDuffs: 1_000)
        else { return XCTFail("a fee-ceiling refusal") }
        XCTAssertFalse(recorded)
        guard case ShieldedTransferCoordinator.CoordinatorError.assetLockFeeRose(let fee) = error else {
            return XCTFail("\(error)")
        }
        XCTAssertEqual(fee, 3_100)
        XCTAssertTrue(isNotSent(SendOutcome(error: error), "failed"))
        XCTAssertNil(LiveCoreTwoStepSend.feeAboveCeiling(
            after: PlatformWalletError.walletOperation("x", payment: .maybeSent), lockDuffs: 1_000))
    }

    func testACoreToShieldedLockIsConfirmedWithItsOwnMinerFee() async throws {
        fees.estimate = .fee(Self.twoStepFee + 500, assetLockMinerFee: 500)
        lockFeeQuote = 2_300
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToShielded)
        XCTAssertEqual(prepared.assetLockMinerFee, 2_300)
        XCTAssertEqual(prepared.fee, Self.twoStepFee + 2_300, "the pool fee plus the lock's own miner fee")
        _ = await confirmSend(executor, prepared)
        XCTAssertEqual(twoStep.runs.last?.lockMinerFee, 2_300, "the ceiling the SDK holds the lock to")

        // Only coins that cannot fund the lock are "not enough"; coins still confirming say so; only an unread quote
        // is a fee that cannot be read now.
        for (answer, expected) in [(AssetLockFeeQuote.Answer.cannotCover, ExternalSendError.balanceNotEnough),
                                   (.coversOnceFinal(confirmingDuffs: 7),
                                    .fundsStillConfirming(confirmingDuffs: 7, nothingUsableYet: false)),
                                   (.unreadable, .feeUnavailable)] {
            lockQuoteAnswer = answer
            for route in [SendRoute.coreToShielded, .coreToIdentity, .coreToPlatform] {
                do {
                    _ = try await prepare(makeExecutor(), route)
                    XCTFail("\(route) \(answer) was prepared")
                } catch {
                    XCTAssertEqual(error as? ExternalSendError, expected, "\(route) \(answer)")
                }
            }
        }
    }

    /// A Max to someone else's identity or Platform address whose lock now costs more than Confirm showed sent nothing
    /// and is a Max not confirmed, so Send plans it again at the reported fee; a typed amount keeps its own outcome.
    func testAMaxWhoseLockFeeRoseIsAMaxNotConfirmed() async throws {
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            twoStep.result = .failed(
                ShieldedTransferCoordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 3_100), assetLockRecorded: false)
            maxLockAnswer = nil
            let executor = makeExecutor()
            let max = try await prepare(executor, route, isMax: true)
            // The coins changed since Confirm's checks: the replan gives another Max, so Send plans it again.
            maxLockAnswer = .max(amountDuffs: max.amount + 10, feeDuffs: maxLockFee)
            let maxOutcome = await confirmSend(executor, max)
            XCTAssertTrue(isNotSent(maxOutcome, "balanceChanged"), "\(route): \(maxOutcome)")
            let typedExecutor = makeExecutor()
            let typed = try await prepare(typedExecutor, route)
            let typedOutcome = await confirmSend(typedExecutor, typed)
            XCTAssertTrue(isNotSent(typedOutcome, "failed"), "\(route): \(typedOutcome)")
        }
        maxLockAnswer = nil
    }

    /// No loop: a Max refused for its fee whose replan, on coins that did not change, would be the same Max at the same
    /// ceiling is not offered again; Send failed says it was not sent.
    func testAMaxRefusedForItsFeeOnUnchangedCoinsIsNotOfferedAgain() async throws {
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            twoStep.result = .failed(
                ShieldedTransferCoordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 3_100), assetLockRecorded: false)
            let executor = makeExecutor()
            let planned = try XCTUnwrap(balances.spendable) - Self.twoStepFee - maxLockFee
            let max = try await prepare(executor, route, amount: planned, isMax: true)
            let outcome = await confirmSend(executor, max)
            XCTAssertTrue(isNotSent(outcome, "failed"), "\(route): \(outcome)")
        }
    }

    /// A lock the SDK would build at more miner fee than confirmed sent nothing: not sent, with Retry.
    func testARisenLockFeeIsNotSent() {
        XCTAssertTrue(isNotSent(SendOutcome(error: CoordinatorError.assetLockFeeRose(feeDuffs: 30_000)), "failed"))
        XCTAssertTrue(isNotSent(SendOutcome(error: CoordinatorError.transferFailed(
            CoordinatorError.assetLockFeeRose(feeDuffs: 30_000))), "failed"))
    }

    /// The executor reads a real coordinator: one that never reached its lock call stopped before the lock (not sent);
    /// once it took the step before the SDK lock call (`beginLockCall`, which the Max drain and the Core asset locks
    /// take), a call that ended without a proof is in progress, so a lock it may have built is never read as "not
    /// sent" (ADR-0006).
    @MainActor
    func testTheExecutorReadsWhetherARealCoordinatorReachedItsLockCall() {
        let fresh = ShieldedTransferCoordinator()
        XCTAssertFalse(fresh.spendCalled)
        guard case .failed(let early, false) = LiveCoreTwoStepSend.result(of: fresh),
              early is TransferStoppedBeforeLock else { return XCTFail("a coordinator before its lock call sent nothing") }

        let locking = ShieldedTransferCoordinator()
        locking.beginLockCall()
        XCTAssertTrue(locking.spendCalled)
        XCTAssertEqual(locking.phase, .locking)
        guard case .failed(let late, false) = LiveCoreTwoStepSend.result(of: locking), late is PaymentMayHaveLeft else {
            return XCTFail("a coordinator at its lock call is in progress, not stopped before the lock")
        }
    }

    /// Every route but a Core and a Shielded source is refused at preparation only by checks Send makes too; Core to
    /// Core builds and signs the transaction, whose binding fee Send never sees, a typed Core asset lock is priced by
    /// its own miner fee quote, and a Shielded source is refused by the SDK's plan of its notes. Pinned per route.
    func testPreparationChecksAsSendDoesOnEveryRouteButACoreAndAShieldedSource() {
        let routes: [SendRoute] = [
            .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded,
            .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded,
            .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity,
        ]
        for route in routes {
            XCTAssertEqual(ExternalSendExecutor.preparationChecksAsSendDoes(route),
                           route.source != .core && route.source != .shielded, "\(route)")
        }
    }

    /// The Identity source's balance is the cached one; the cache holds no zero, so without it Platform is asked, and
    /// an identity Platform reports empty is empty (not enough), not an unreadable balance Try again can never read.
    @MainActor
    func testAnIdentityWithoutACachedBalanceIsReadFromPlatform() async {
        let network = FakeIdentityNetworkBalance()
        let id = Data(repeating: 7, count: 32)
        var snapshot: (credits: UInt64?, id: Data?) = (5_000, id)
        var balances = LiveExternalSendBalances()
        balances.identitySnapshot = { snapshot }
        balances.identityNetworkBalance = network
        let cached = await balances.spendableBalance(of: .identity)
        XCTAssertEqual(cached, 5_000)
        XCTAssertTrue(network.reads.isEmpty, "a cached balance is not asked again")

        snapshot = (nil, id)
        network.credits = 0
        let empty = await balances.spendableBalance(of: .identity)
        XCTAssertEqual(empty, 0)
        XCTAssertEqual(network.reads, [id])
        network.credits = nil
        let unread = await balances.spendableBalance(of: .identity)
        XCTAssertNil(unread)
        snapshot = (nil, nil)
        let noIdentity = await balances.spendableBalance(of: .identity)
        XCTAssertNil(noIdentity)
    }

    /// Every phase that is not an outcome is read the same way: a call that ended without a failure before its lock
    /// call started nothing; after it, it is in progress. The phases are named, so a new one must be decided.
    func testEveryUnfinishedPhaseIsReadByWhetherTheLockCallWasReached() {
        let phases: [ShieldedTransferCoordinator.Phase] = [.idle, .signing, .locking, .proving, .broadcasting, .failed("x")]
        for phase in phases {
            let early = LiveCoreTwoStepSend.result(
                phase: phase, lastFailure: nil, keptLock: nil, sentNothing: false, spendCalled: false)
            guard case .failed(let error, false) = early, error is TransferStoppedBeforeLock else {
                return XCTFail("\(phase) before the lock call: expected a stop before the lock, got \(early)")
            }
            let late = LiveCoreTwoStepSend.result(
                phase: phase, lastFailure: nil, keptLock: nil, sentNothing: false, spendCalled: true)
            guard case .failed(let lateError, false) = late, lateError is PaymentMayHaveLeft else {
                return XCTFail("\(phase) at the lock call: expected in progress, got \(late)")
            }
        }
    }

    /// The Max drain preview read again: a changed wallet, network or manager is the caller's own context error,
    /// whatever the read returned; a failed read in the same context is a Max not confirmed; a read in the same
    /// context is the preview.
    @MainActor
    func testTheDrainPreviewReadAgainTellsAChangedContextFromAFailedRead() async throws {
        final class Manager {}
        struct ReadFailed: Error {}
        struct Changed: Error {}
        struct NoManager: Error {}
        let begun = Manager()
        func read(_ result: Result<Int, Error>, current: Result<Manager, Error>) async -> Result<Int, Error> {
            do {
                return .success(try await CoreShieldedDrainService.previewAgain(
                    begunWith: begun, read: { try result.get() }, currentManager: { try current.get() },
                    contextChanged: Changed(), logPrefix: "test"))
            } catch {
                return .failure(error)
            }
        }
        let same = await read(.success(7), current: .success(begun))
        XCTAssertEqual(try? same.get(), 7)
        let changes: [(Result<Int, Error>, Result<Manager, Error>)] = [
            (.success(7), .success(Manager())), (.failure(ReadFailed()), .failure(NoManager())),
            (.failure(CancellationError()), .success(Manager())),
        ]
        for (result, current) in changes {
            guard case .failure(let error) = await read(result, current: current), error is Changed else {
                return XCTFail("a changed context is the caller's context error")
            }
        }
        for failed in [ReadFailed() as Error, CancellationError()] {
            guard case .failure(CoordinatorError.drainPreviewUnreadable(let inner)) = await read(
                .failure(failed), current: .success(begun))
            else { return XCTFail("a failed read in the same context is a Max not confirmed, whatever it threw") }
            // The old Send words it as the read's own error, as before the shared re-read.
            XCTAssertEqual(CoordinatorError.drainPreviewUnreadable(inner).errorDescription, failed.localizedDescription)
            XCTAssertTrue(isNotSent(SendOutcome(error: TransferStoppedBeforeLock(
                underlying: CoordinatorError.drainPreviewUnreadable(inner))), "balanceChanged"))
        }
    }

    private static let heldLock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0xAB, count: 32), vout: 1)

    /// A failure the wallet classes lock held at the lock this send built put the money in it: the send reports that
    /// lock, wrapped by the coordinator or not. A lock the wallet names that this send did not build, or no lock kept,
    /// is not this send's: decided as before.
    func testAFailureTheWalletClassesLockHeldAtThisSendsLockReportsIt() throws {
        let outPoint = try XCTUnwrap(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xAB, count: 32) + Data([1, 0, 0, 0])))
        let failure = PlatformWalletError.transactionBroadcastUnconfirmed(
            "unconfirmed", payment: PlatformPaymentClass(delivery: .lockHeld(outPoint), isRetryable: false))
        for lastFailure in [failure as Error, ShieldedTransferCoordinator.CoordinatorError.transferFailed(failure)] {
            let result = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: lastFailure, keptLock: Self.heldLock)
            guard case .lockHeld(let lock, _) = result else { return XCTFail("expected lockHeld, got \(result)") }
            XCTAssertEqual(lock, Self.heldLock)

            let otherLock = HeldAssetLock(fundingTypeRaw: 5, txidWire: Data(repeating: 0xCD, count: 32), vout: 0)
            guard case .failed(_, true) = LiveCoreTwoStepSend.result(
                phase: .failed("x"), lastFailure: lastFailure, keptLock: otherLock)
            else { return XCTFail("an earlier lock the wallet names is not this send's") }
            guard case .failed(_, false) = LiveCoreTwoStepSend.result(
                phase: .failed("x"), lastFailure: lastFailure, keptLock: nil)
            else { return XCTFail("a send that kept no lock is not held") }
        }
    }

    /// A lock the coordinator keeps is no proof the money is in it (the wallet may have dropped the row, or the
    /// Platform step may have been submitted): without the wallet's lock-held class the send is decided as before,
    /// in flight while a lock is recorded, never "held".
    func testAKeptLockTheWalletDoesNotClassLockHeldIsNotReportedHeld() {
        for failure in [PlatformWalletError.walletOperation("store failed", payment: .maybeSent) as Error,
                        PlatformWalletError.transactionBroadcastUnconfirmed("unconfirmed")] {
            let result = LiveCoreTwoStepSend.result(phase: .failed("x"), lastFailure: failure, keptLock: Self.heldLock)
            guard case .failed(_, true) = result else { return XCTFail("expected a recorded failure, got \(result)") }
        }
    }

    /// A definite broadcast rejection removes the lock again (`keepsLockForRetry`), so the coordinator records no
    /// lock. Rust classes it not sent, so the coordinator's verdict (`SpendFailureProof`) is sent nothing: the money is
    /// still in Core and Send fails with Retry instead of reporting a payment in progress. Without that verdict the
    /// same failure may have paid: in progress.
    func testARejectedLockIsNotReportedAndTheSendIsNotSent() {
        let rejected = PlatformWalletError.transactionBroadcastRejected(
            "rejected", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertFalse(ShieldedTransferCoordinator.keepsLockForRetry(after: rejected))
        let failure = ShieldedTransferCoordinator.CoordinatorError.transferFailed(rejected)
        let sentNothing = SpendFailureProof.sentNothing(failure, afterSpendCall: true)
        XCTAssertTrue(sentNothing)
        let result = LiveCoreTwoStepSend.result(
            phase: .failed("x"), lastFailure: failure, keptLock: nil, sentNothing: sentNothing, spendCalled: true)
        guard case .failed(let error, let recorded) = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertFalse(recorded)
        guard case .notSent(.rejected) = SendOutcome(error: error) else {
            return XCTFail("expected notSent(rejected), got \(SendOutcome(error: error))")
        }
        let unproven = LiveCoreTwoStepSend.result(
            phase: .failed("x"), lastFailure: failure, keptLock: nil, sentNothing: false, spendCalled: true)
        guard case .failed(let mayHaveLeft, false) = unproven, case .inFlight = SendOutcome(error: mayHaveLeft) else {
            return XCTFail("expected in progress without the verdict, got \(unproven)")
        }
    }

    func testAFailureWithoutAnErrorIsStillAFailure() {
        let result = LiveCoreTwoStepSend.result(phase: .idle, lastFailure: nil, keptLock: nil)
        guard case .failed(_, let recorded) = result else { return XCTFail("expected failed, got \(result)") }
        XCTAssertFalse(recorded)
    }

    // MARK: - Core to Core: a dash: payment request (AC-15)

    private static let requestURL = URL(fileURLWithPath: "/pay/1")

    private let verifiedRequest = BIP70ConfirmationBox.fixture(address: coreAddress, amount: amount)

    private var requestDestination: Destination {
        Destination(type: .coreAddress, text: Self.coreAddress, paymentRequestURL: Self.requestURL,
                    verifiedRequest: verifiedRequest)
    }

    private func prepareRequest(
        _ executor: ExternalSendExecutor, amount: UInt64 = amount
    ) async throws -> PreparedExternalSend {
        try await executor.prepare(route: .coreToCore, destination: requestDestination, amount: amount, isMax: false, sweepCredits: nil)
    }

    func testPaymentRequestPreparesThroughTheBIP70SeamWithItsBindingFeeAndNeitherPostsNorBroadcasts() async throws {
        let prepared = try await prepareRequest(makeExecutor())

        XCTAssertEqual(paymentRequest.prepareCalls.count, 1)
        XCTAssertIdentical(paymentRequest.prepareCalls.first, verifiedRequest, "the request fetched at open")
        XCTAssertEqual(prepared.route, .coreToCore)
        XCTAssertEqual(prepared.amount, Self.amount)
        XCTAssertEqual(prepared.fee, Self.coreFee, "Confirm shows the built transaction's fee")
        XCTAssertEqual(paymentRequest.sends, 0, "prepare neither POSTs the Payment nor broadcasts (ADR-0039)")
        XCTAssertTrue(standard.prepareCalls.isEmpty, "a payment request never takes the standard send")
        XCTAssertTrue(fees.calls.isEmpty)
        XCTAssertTrue(logged.isEmpty, "preparing is not an outcome")
    }

    /// Testnet and devnet share address bytes, so a request verified on one would build on the other.
    func testAPaymentRequestVerifiedOnAnotherNetworkIsRefusedBeforeAnythingIsBuilt() async throws {
        balances.spendable = Self.amount * 10
        do {
            _ = try await prepareRequest(
                makeExecutor(paymentNetwork: .devnet), amount: verifiedRequest.confirmation.amount)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .refused(.failed), "a refusal of the send, not a fee failure")
        }
        XCTAssertTrue(paymentRequest.prepareCalls.isEmpty, "nothing is built")
    }

    // MARK: Platform to Core Max at dispatch

    func testPlatformToCoreMaxWhoseWithdrawableBalanceChangedSinceConfirmSendsNothing() async throws {
        balances.spendable = Self.amount * 10
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore, isMax: true)
        platformFunding.withdrawableMax = Self.amount + 1

        let outcome = await confirmSend(executor, prepared)

        guard case .notSent(.balanceChanged) = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertTrue(credits.runs.isEmpty, "nothing is withdrawn")
    }

    /// The wallet was checked before the dispatch-time balance read; the seam withdraws from the wallet active when it
    /// runs, so a switch during the read must stop the send even when the read still answers the planned amount.
    func testPlatformToCoreMaxIsRefusedWhenTheWalletChangesDuringTheBalanceRead() async throws {
        balances.spendable = Self.amount * 10
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore, isMax: true)
        platformFunding.whileReadingWithdrawableMax = { [unowned self] in
            context = ExternalSendContext(walletId: Data([2]), network: .testnet)
        }

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertTrue(credits.runs.isEmpty, "nothing is withdrawn")
    }

    /// A Max the SDK does not confirm at send sends nothing and is a Max not confirmed, so Send plans it again and
    /// says why: the probe threw, the SDK answered without a maximum (a timeout it reports as a refusal, a balance gone
    /// below what can be withdrawn, an acceptance with no range), or the maximum moved.
    func testPlatformToCoreMaxTheSDKDoesNotConfirmAtSendSendsNothing() async throws {
        let cases: [(PlatformWithdrawalMaxProbe, String)] = [
            (.failed, "balanceChanged"),
            (.answered(.answer(1, canWithdraw: false, reason: "Request timed out")), "balanceChanged"),
            (.answered(.answer(1, canWithdraw: false, reason: "Insufficient balance")), "balanceChanged"),
            (.answered(.answer(1, canWithdraw: true)), "balanceChanged"),
            (.answered(.answer(1, canWithdraw: false, reason: "Below the minimum", maxCredits: (Self.amount + 1) * 1000)),
             "balanceChanged"),
        ]
        for (probe, reason) in cases {
            balances.spendable = Self.amount * 10
            let executor = makeExecutor()
            let prepared = try await prepare(executor, .platformToCore, isMax: true)
            platformFunding.withdrawalProbe = probe

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isNotSent(outcome, reason), "\(probe): \(outcome)")
            XCTAssertTrue(credits.runs.isEmpty)
            platformFunding.withdrawalProbe = nil
        }
    }

    func testPlatformToCoreMaxStillPayingTheConfirmedAmountWithdraws() async throws {
        balances.spendable = Self.amount * 10
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore, isMax: true)

        let outcome = await confirmSend(executor, prepared)

        guard case .sent = outcome else { return XCTFail("got \(outcome)") }
        XCTAssertEqual(credits.runs.count, 1)
    }

    func testPaymentRequestWithAnAmountOtherThanTheRequestsIsRefusedBeforeAnythingIsBuilt() async throws {
        do {
            _ = try await prepareRequest(makeExecutor(), amount: Self.amount - 1)
            XCTFail("expected feeUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .feeUnavailable)
        }
        XCTAssertTrue(paymentRequest.prepareCalls.isEmpty, "nothing is signed for an amount the request does not ask")
        XCTAssertTrue(balances.reads.isEmpty)

        let prepared = try await prepareRequest(makeExecutor(), amount: verifiedRequest.confirmation.amount)
        XCTAssertEqual(prepared.amount, verifiedRequest.confirmation.amount)
    }

    func testPaymentRequestAsksForThePINOnlyOnConfirmsSendForTheWholeDebit() async throws {
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "Continue asks for no PIN (ADR-0093)")

        await assertAuthorized(executor, prepared)

        XCTAssertEqual(prompt.spendAmounts, [Self.amount + Self.coreFee], "the request's amount plus the built fee")
        XCTAssertEqual(paymentRequest.sends, 0, "the prompt neither posts nor broadcasts")
        let outcome7 = await executor.send(prepared)
        XCTAssertTrue(isSent(outcome7))
        XCTAssertEqual(paymentRequest.sends, 1)
    }

    func testPaymentRequestPreparedSendExposesItsTxidWire() async throws {
        let prepared = try await prepareRequest(makeExecutor())

        XCTAssertEqual(prepared.txidWire, Data(repeating: 0xb2, count: 32))
    }

    func testPaymentRequestAuthenticationCancelledOrFailedPreparesNothing() async throws {
        let executor = makeExecutor()
        for (code, expected) in [(cancelledCode, ExternalSendError.authenticationCancelled),
                                 (failedCode, .authenticationFailed)] {
            paymentRequest.prepareError = walletSendError(code)
            do {
                _ = try await prepareRequest(executor)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, expected)
            }
        }
        XCTAssertEqual(paymentRequest.sends, 0)
        XCTAssertNil(paymentRequest.lastPrepared)
        XCTAssertTrue(logged.isEmpty, "a cancel is not an outcome; it returns to Send")
    }

    func testPaymentRequestFetchOrBuildFailureBlocksConfirmWithFeeUnavailable() async throws {
        let executor = makeExecutor()
        let cases: [(Error, ExternalSendError)] = [
            (walletSendError(99), .feeUnavailable),
            // Refused before the PIN, read by the one reading of a failed send: it keeps its reason.
            (BIP70Error.expired, .refused(.expired)),
            (walletSendError(offlineCode), .refused(.offline)),
        ]
        for (error, expected) in cases {
            paymentRequest.prepareError = error
            do {
                _ = try await prepareRequest(executor)
                XCTFail("expected \(expected) for \(error)")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, expected)
            }
        }
        XCTAssertEqual(paymentRequest.sends, 0)
    }

    func testPaymentRequestBindingFeeNoLongerFittingDiscardsThePreparedSend() async {
        balances.spendable = Self.amount + Self.coreFee - 1
        do {
            _ = try await prepareRequest(makeExecutor())
            XCTFail("expected balanceNotEnough")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }

        XCTAssertEqual(balances.reads, [.core])
        XCTAssertEqual(paymentRequest.sends, 0)
        XCTAssertNil(paymentRequest.lastPrepared, "the prepared send is discarded, releasing its inputs")
    }

    func testPaymentRequestSendPostsAndBroadcastsOnceThroughTheSeamAndReportsSent() async throws {
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)
        XCTAssertEqual(paymentRequest.sends, 0)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isSent(outcome), "\(outcome)")
        XCTAssertEqual(paymentRequest.sends, 1)
        XCTAssertEqual(standard.broadcasts, 0)
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(isSent(logged[0]))
    }

    func testPaymentRequestSendTwiceRunsTheSeamOnce() async throws {
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)
        _ = await confirmSend(executor, prepared)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isInFlight(outcome), "\(outcome)")
        XCTAssertEqual(paymentRequest.sends, 1)
    }

    /// The BIP70 send POSTs the Payment before it broadcasts (BIP70PaymentService.swift:303-327), so a POST or ack
    /// failure leaves the signed bytes with the merchant, who may broadcast them itself: not provably unsent. A
    /// retry would rebuild a conflicting spend, so it is `inFlight`, never `notSent`.
    func testPaymentRequestPostOrAckFailureIsInFlightNeverNotSent() async throws {
        paymentRequest.sendError = BIP70Error.paymentNotAcknowledged(
            txHashDisplay: Data(repeating: 0xb2, count: 32), reason: "timeout")
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isInFlight(outcome), "\(outcome)")
        XCTAssertEqual(paymentRequest.sends, 1, "no retry of the POST or the broadcast")
        XCTAssertTrue(logged.last.map(isInFlight) ?? false)
    }

    func testPaymentRequestBroadcastWithoutAcceptanceVerdictIsInFlight() async throws {
        paymentRequest.sendError = BIP70Error.broadcastOutcomeUnknown(
            txHashDisplay: Data(repeating: 0xb2, count: 32), reason: "no acceptance signal")
        let executor = makeExecutor()

        let outcome = await confirmSend(executor, try await prepareRequest(executor))

        XCTAssertTrue(isInFlight(outcome), "\(outcome)")
        XCTAssertEqual(paymentRequest.sends, 1)
    }

    func testPaymentRequestRejectedBroadcastIsNotSentRejected() async throws {
        paymentRequest.sendError = SenderError.transactionRejected(txid: "t", reason: "bad-txns")
        let executor = makeExecutor()

        let outcome = await confirmSend(executor, try await prepareRequest(executor))

        XCTAssertTrue(isNotSent(outcome, "rejected"), "\(outcome)")
        XCTAssertTrue(logged.last.map { isNotSent($0, "rejected") } ?? false)
    }

    func testPaymentRequestUnprovenFailureIsInFlight() async throws {
        paymentRequest.sendError = NSError(domain: "unmapped", code: 1)
        let executor = makeExecutor()

        let outcome = await confirmSend(executor, try await prepareRequest(executor))

        XCTAssertTrue(isInFlight(outcome), "any doubt is inFlight (ADR-0040): \(outcome)")
    }

    func testPaymentRequestSendExposesTheMerchantCallbackURLOnlyAfterItSucceeded() async throws {
        let callback = URL(fileURLWithPath: "/callback/paid")
        paymentRequest.callbackURL = callback
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)
        XCTAssertNil(prepared.callbackURL, "nothing to open before send")

        _ = await confirmSend(executor, prepared)

        XCTAssertEqual(prepared.callbackURL, callback, "the flow opens it as the current Send does")
    }

    func testPaymentRequestWithoutCallbackOrAFailedSendHasNoCallbackURL() async throws {
        let executor = makeExecutor()
        let plain = try await prepareRequest(executor)
        _ = await confirmSend(executor, plain)
        XCTAssertNil(plain.callbackURL, "the merchant gave none")

        paymentRequest.callbackURL = URL(fileURLWithPath: "/callback/paid")
        paymentRequest.sendError = BIP70Error.broadcastOutcomeUnknown(
            txHashDisplay: Data(repeating: 0xb2, count: 32), reason: "no acceptance signal")
        let failed = try await prepareRequest(executor)
        _ = await confirmSend(executor, failed)
        XCTAssertNil(failed.callbackURL, "only a sent payment opens the callback")
    }

    func testOtherRoutesNeverHaveACallbackURL() async throws {
        let executor = makeExecutor()
        for route in [SendRoute.coreToCore] + twoStepRoutes {
            let prepared = try await prepare(executor, route)
            _ = await confirmSend(executor, prepared)
            XCTAssertNil(prepared.callbackURL, "\(route)")
        }
    }

    /// A plain dash: link another app opened: the sender hears back once the transaction was broadcast, as the
    /// current Send does after `sendCompletedToAddress`.
    func testStandardSendOfALinkAnotherAppOpenedExposesThePayAckOnlyAfterItWasSent() async throws {
        standard.txHash = Data([0xd7] + [UInt8](repeating: 0x5d, count: 31))
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .coreToCore,
            destination: Destination(type: .coreAddress, text: Self.coreAddress, callbackScheme: "app"),
            amount: Self.amount, isMax: false, sweepCredits: nil)
        XCTAssertNil(prepared.callbackURL, "nothing to open before send")

        _ = await confirmSend(executor, prepared)

        XCTAssertEqual(
            prepared.callbackURL?.absoluteString,
            "app://callback=payack&address=\(Self.coreAddress)"
                + "&txid=d7" + String(repeating: "5d", count: 31))
    }

    private func prepareLinkAnotherAppOpened(
        _ executor: ExternalSendExecutor, _ route: SendRoute, amount: UInt64 = amount
    ) async throws -> PreparedExternalSend {
        let plain = destination(for: route)
        return try await executor.prepare(
            route: route, destination: Destination(type: plain.type, text: plain.text, callbackScheme: "app"),
            amount: amount, isMax: false, sweepCredits: nil)
    }

    /// The pay-ack carries a Core txid and a Platform or Shielded send names none, so a sent one opens nothing.
    func testRoutedSendOfALinkAnotherAppOpenedHasNoCallbackURLEvenAfterItWasSent() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes + creditRoutes {
            let prepared = try await prepareLinkAnotherAppOpened(executor, route)

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isSent(outcome), "\(route)")
            XCTAssertNil(prepared.callbackURL, "\(route)")
        }
    }

    func testIdentitySendOfALinkAnotherAppOpenedHasNoCallbackURLEvenAfterItWasSent() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            let prepared = try await prepareLinkAnotherAppOpened(executor, route, amount: Self.identityAmount)

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isSent(outcome), "\(route)")
            XCTAssertNil(prepared.callbackURL, "\(route)")
        }
    }

    func testRoutedSendThatWasNotSentHasNoCallbackURL() async throws {
        let executor = makeExecutor()
        let twoStepResults: [CoreTwoStepResult] = [
            .unconfirmed, .failed(CoordinatorError.noWallet, assetLockRecorded: false),
        ]
        for result in twoStepResults {
            twoStep.result = result
            for route in twoStepRoutes {
                let prepared = try await prepareLinkAnotherAppOpened(executor, route)
                _ = await confirmSend(executor, prepared)
                XCTAssertNil(prepared.callbackURL, "only a sent payment opens the callback: \(route) \(result)")
            }
        }
        for result in [CreditsSendResult.unconfirmed, .notStarted] {
            credits.result = result
            identityTopUp.result = result
            for route in creditRoutes {
                let prepared = try await prepareLinkAnotherAppOpened(executor, route)
                _ = await confirmSend(executor, prepared)
                XCTAssertNil(prepared.callbackURL, "only a sent payment opens the callback: \(route) \(result)")
            }
        }
    }

    func testStandardSendWithoutASchemeHasNoCallbackURL() async throws {
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .coreToCore, destination: Destination(type: .coreAddress, text: Self.coreAddress),
            amount: Self.amount, isMax: false, sweepCredits: nil)

        _ = await confirmSend(executor, prepared)

        XCTAssertNil(prepared.callbackURL, "a scanned, pasted or typed address has no sender")
    }

    func testStandardSendThatWasNotSentHasNoCallbackURL() async throws {
        let executor = makeExecutor()
        let outcomes: [CoreTransactionBroadcastOutcome] = [
            .rejected(txid: "t", reason: "bad-txns"), .unknown(txid: "t", reason: "no acceptance signal"),
        ]
        for outcome in outcomes {
            standard.broadcastOutcome = outcome
            let prepared = try await executor.prepare(
                route: .coreToCore,
                destination: Destination(type: .coreAddress, text: Self.coreAddress, callbackScheme: "app"),
                amount: Self.amount, isMax: false, sweepCredits: nil)

            _ = await confirmSend(executor, prepared)

            XCTAssertNil(prepared.callbackURL, "only a sent payment opens the callback: \(outcome)")
        }
    }

    func testPaymentRequestDiscardPostsAndBroadcastsNothing() async throws {
        let executor = makeExecutor()
        let prepared = try await prepareRequest(executor)

        executor.discard(prepared)
        let outcome = await confirmSend(executor, prepared)

        XCTAssertEqual(paymentRequest.sends, 0)
        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertEqual(logged.count, 1, "Cancel is no outcome; only the later send logs")
    }

    /// The request is carried from open to Confirm, so an unsent prepared send gives its single-use claim back for
    /// the next Continue; a send that ran keeps it.
    func testPaymentRequestDiscardReleasesTheRequestOnlyWhileUnsent() async throws {
        let executor = makeExecutor()
        let discarded = try await prepareRequest(executor)

        executor.discard(discarded)
        executor.discard(discarded)
        XCTAssertEqual(paymentRequest.releases, 1, "released once")

        let sent = try await prepareRequest(executor)
        _ = await confirmSend(executor, sent)
        executor.discard(sent)
        XCTAssertEqual(paymentRequest.releases, 1, "a send that ran keeps its claim")
    }

    func testPaymentRequestBindingFeeNoLongerFittingReleasesTheRequest() async {
        balances.spendable = Self.amount + Self.coreFee - 1

        _ = try? await prepareRequest(makeExecutor())

        XCTAssertEqual(paymentRequest.releases, 1)
    }

    func testPlainCoreDestinationStillUsesTheStandardSeam() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToCore)
        _ = await confirmSend(executor, prepared)

        XCTAssertEqual(standard.prepareCalls.count, 1)
        XCTAssertEqual(standard.broadcasts, 1)
        XCTAssertTrue(paymentRequest.prepareCalls.isEmpty)
        XCTAssertEqual(paymentRequest.sends, 0)
    }

    // MARK: - Two-step routes: the PIN on Confirm's Send (ADR-0093)

    func testTwoStepARefusedPromptOnConfirmsSendSendsNothing() async throws {
        await assertARefusedPromptSendsNothing(twoStepRoutes)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    func testTwoStepAsksForTheWholeDebitThroughTheGateOnConfirmsSendOnly() async throws {
        let executor = makeExecutor()
        var debits: [UInt64] = []
        for route in twoStepRoutes {
            let prepared = try await prepare(executor, route)
            XCTAssertEqual(prompt.spendAmounts.count, debits.count, "\(route): Continue asks for no PIN")
            await assertAuthorized(executor, prepared)
            debits.append(prepared.amount + prepared.fee)
        }
        XCTAssertEqual(prompt.spendAmounts, debits, "the amount plus the fee Confirm showed")
    }

    func testTwoStepSendsNothingToTheStandardSeam() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let prepared = try await prepare(executor, route)
            _ = await confirmSend(executor, prepared)
        }

        XCTAssertTrue(standard.prepareCalls.isEmpty, "only Core to Core uses the standard send")
    }

    // MARK: - Two-step routes: prepare

    func testTwoStepPrepareRecomputesTheBindingFeeAndStartsNoAssetLock() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes {
            fees.estimate = .fee(Self.twoStepFee + UInt64(fees.calls.count))
            let prepared = try await prepare(executor, route)

            XCTAssertEqual(prepared.route, route)
            XCTAssertEqual(prepared.amount, Self.amount)
            XCTAssertEqual(prepared.fee, Self.twoStepFee + UInt64(fees.calls.count - 1), "\(route)")
        }
        XCTAssertEqual(fees.calls.map(\.route), twoStepRoutes)
        XCTAssertEqual(fees.calls.map(\.amount), twoStepRoutes.map { _ in Self.amount })
        XCTAssertTrue(twoStep.runs.isEmpty, "prepare never starts an asset lock")
        XCTAssertTrue(logged.isEmpty)
    }

    // MARK: Platform funding step

    func testPlatformToCoreWhereTheSDKCannotWithdrawTheAmountIsBalanceNotEnoughAtPrepare() async {
        balances.spendable = Self.amount * 10
        platformFunding.withdrawal = .notFundable
        await assertPrepareThrows(.platformToCore, .balanceNotEnough)
        XCTAssertEqual(platformFunding.withdrawalAmounts, [Self.amount])
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// Preparation asks the SDK once for a Platform to Core amount and takes the fee and the verdict from that answer:
    /// a refusal is the amount refused (Send asks again and shows the SDK's reason), even where the fee estimate alone
    /// would fail on it, as the live estimator does; the estimator is not asked.
    func testPlatformToCorePreparationTakesItsFeeAndVerdictFromOnePreflight() async throws {
        balances.spendable = Self.amount * 10
        fees.estimate = .unavailable
        platformFunding.withdrawal = .notFundable
        await assertPrepareThrows(.platformToCore, .balanceNotEnough)
        platformFunding.withdrawal = .fundable
        let prepared = try await prepare(makeExecutor(), .platformToCore)
        XCTAssertEqual(prepared.fee, Self.twoStepFee, "the preflight's fee")
        XCTAssertEqual(platformFunding.withdrawalAmounts, [Self.amount, Self.amount], "one preflight each")
        XCTAssertFalse(fees.calls.contains { $0.route == .platformToCore })
    }

    func testPlatformToCoreWithoutAPreflightIsBalanceUnavailable() async {
        balances.spendable = Self.amount * 10
        platformFunding.withdrawal = .unknown
        await assertPrepareThrows(.platformToCore, .balanceUnavailable)
    }

    /// Preparation of a Shielded source asks the SDK's plan, not Send's one-transition ceiling: a typed amount only
    /// more notes than one transition spends would cover is refused by the plan (code 78) and goes back to Send, Max
    /// typed, whatever the ceiling Send read; Send marks it with that reason.
    func testPreparationOfAShieldedSourceIsDecidedByTheSDKPlanNotTheCeiling() async throws {
        balances.spendable = Self.amount * 10
        for route in shieldedCoordinatorRoutes {
            platformFunding.shieldedCeiling = Self.amount * 1000 - 1
            shieldedPlans.error = nil
            _ = try await prepare(makeExecutor(), route)
            platformFunding.shieldedCeiling = nil
            _ = try await prepare(makeExecutor(), route)
            shieldedPlans.error = PlatformWalletError.shieldedSpendTooManyNotes("78", payment: Self.planRefused)
            await assertPrepareThrows(route, .amountRefused(.tooManyNotes))
        }
        shieldedPlans.error = nil
    }

    /// Preparation refuses a typed Platform to Shielded amount above the SDK's shield capacity, as Send does, and
    /// reads a preflight that threw as an unreadable balance; an amount within the capacity is prepared.
    func testPreparationChecksAPlatformToShieldedAmountAgainstTheShieldCapacity() async throws {
        balances.spendable = Self.amount * 10
        func capacity(_ maxCredits: UInt64) -> PlatformShieldCapacity {
            PlatformShieldCapacity(canShield: true, accountBalanceCredits: 10_000_000_000,
                                   usableBalanceCredits: 10_000_000_000, feeReserveCredits: 0,
                                   maxShieldableCredits: maxCredits)
        }
        platformFunding.capacity = capacity(Self.amount * 1000 - 1)
        await assertPrepareThrows(.platformToShielded, .balanceNotEnough)
        platformFunding.capacity = nil
        await assertPrepareThrows(.platformToShielded, .balanceUnavailable)
        platformFunding.capacity = capacity(Self.amount * 1000)
        _ = try await prepare(makeExecutor(), .platformToShielded)
        XCTAssertTrue(credits.runs.isEmpty)
    }

    // MARK: Slow network on the Core asset-lock routes

    /// A lock whose proof is late keeps the send running for minutes: past the delay the prepared send reports it
    /// once, and the send still ends with the funding call's result.
    func testACoreAssetLockSendStillRunningPastTheDelayReportsASlowNetworkOnce() async throws {
        balances.spendable = Self.amount * 10
        let executor = makeExecutor(slowNetworkDelay: .milliseconds(20))
        let prepared = try await prepare(executor, .coreToShielded)
        var reports = 0
        prepared.onSlowNetwork = { reports += 1 }
        let release = AsyncStream<Void>.makeStream()
        twoStep.suspension = { for await _ in release.stream { return } }

        let send = Task { await confirmSend(executor, prepared) }
        while reports == 0 { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(60))
        release.continuation.yield()

        let outcome = await send.value
        guard case .sent = outcome else { return XCTFail("expected .sent, got \(outcome)") }
        XCTAssertEqual(reports, 1)
    }

    func testACoreAssetLockSendThatFinishesBeforeTheDelayReportsNoSlowNetwork() async throws {
        balances.spendable = Self.amount * 10
        let executor = makeExecutor(slowNetworkDelay: .milliseconds(50))
        let prepared = try await prepare(executor, .coreToShielded)
        var reports = 0
        prepared.onSlowNetwork = { reports += 1 }

        let outcome = await confirmSend(executor, prepared)
        try await Task.sleep(for: .milliseconds(100))
        guard case .sent = outcome else { return XCTFail("expected .sent, got \(outcome)") }
        XCTAssertEqual(reports, 0)
    }

    func testPlatformToCoreTheSDKCanWithdrawPrepares() async throws {
        balances.spendable = Self.amount * 10
        _ = try await prepare(makeExecutor(), .platformToCore)
        XCTAssertEqual(platformFunding.withdrawalAmounts, [Self.amount])
    }

    /// A balance that fits the amount and the fee in credits but not in whole duffs (the fee rounds up, the balance
    /// down): the SDK's preflight says it fits, so prepare does not refuse it on the duff aggregate.
    func testPlatformToCoreFitsByTheSDKPreflightNotByTheDuffAggregate() async throws {
        fees.estimate = .fee(Self.twoStepFee)
        balances.spendable = Self.amount + Self.twoStepFee - 1
        platformFunding.withdrawal = .fundable

        let prepared = try await prepare(makeExecutor(), .platformToCore)

        XCTAssertEqual(prepared.amount, Self.amount)
        XCTAssertEqual(platformFunding.withdrawalAmounts, [Self.amount])
        XCTAssertFalse(balances.reads.contains(.platform), "the duff aggregate is not read for Platform to Core")
    }

    /// The Max withdraws exactly the SDK's maximum, so prepare checks it like a typed amount.
    func testPlatformToCoreMaxIsCheckedLikeATypedAmount() async throws {
        balances.spendable = Self.amount * 10
        platformFunding.withdrawal = .notFundable
        await assertPrepareThrows(.platformToCore, .balanceNotEnough, isMax: true)
        platformFunding.withdrawal = .fundable
        _ = try await prepare(makeExecutor(), .platformToCore, isMax: true)
        XCTAssertEqual(platformFunding.withdrawalAmounts, [Self.amount, Self.amount])
    }

    func testPlatformToPlatformTheSDKRefusesIsBalanceNotEnoughAtPrepare() async {
        balances.spendable = Self.amount * 10
        platformFunding.transfer = .notFundable
        await assertPrepareThrows(.platformToPlatform, .balanceNotEnough)
        XCTAssertEqual(platformFunding.transferRequests, ["dash1-platform-recipient \(Self.amount)"])
        XCTAssertTrue(credits.runs.isEmpty)
    }

    func testPlatformToPlatformWithoutAPreflightAnswerIsBalanceUnavailable() async {
        balances.spendable = Self.amount * 10
        platformFunding.transfer = .unknown
        await assertPrepareThrows(.platformToPlatform, .balanceUnavailable)
    }

    /// Confirm shows the most the SDK says the transfer can be charged, rounded up to duffs, and the transfer is held
    /// to that figure; the estimator and the aggregate balance are not asked.
    func testAPlatformTransferIsPricedAndHeldToTheSDKsReserve() async throws {
        balances.spendable = 0
        platformFunding.transfer = .withdrawal(.answer(Self.amount * 1000, canWithdraw: true, feeCredits: 260_122_500))
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToPlatform)
        XCTAssertEqual(prepared.fee, 260_123)
        XCTAssertTrue(fees.calls.isEmpty)
        XCTAssertTrue(balances.reads.isEmpty)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(LiveShieldedPlatformSend.platformFeeLimitCredits(
            route: .platformToPlatform, bindingFeeDuffs: prepared.fee)), 260_122_500)

        platformFunding.transfer = .withdrawal(.answer(Self.amount * 1000, canWithdraw: true, feeCredits: 0))
        await assertPrepareThrows(.platformToPlatform, .feeUnavailable)
    }

    /// The aggregate balance covers the amount and fee, but one transfer spends one account, which the SDK's preflight
    /// for the recipient counts.
    func testPlatformToPlatformAggregateEnoughButTheSDKsRangeIsNotIsRefusedAtPrepare() async throws {
        let amount: UInt64 = 1_000_000
        balances.spendable = amount * 3
        var maximum: UInt64? = amount - 1
        let funding = LivePlatformSendFunding(
            fundingCandidates: FakeFundingCandidates(), withdrawalPreflight: { _ in nil },
            transferPreflight: { _, credits in
                maximum.map { .answer(credits, canWithdraw: credits <= $0 * 1000, maxCredits: $0 * 1000) }
            })
        let executor = ExternalSendExecutor(
            standardSend: standard, paymentRequestSend: paymentRequest, twoStep: twoStep, creditsSend: credits,
            identityTopUp: identityTopUp, identityCredits: identityCredits, fees: fees, balances: balances,
            drainPreview: drainPreview, platformFunding: funding, prompt: prompt,
            logOutcome: { [unowned self] in logged.append($0); loggedLines.append($1) })

        do {
            _ = try await prepare(executor, .platformToPlatform, amount: amount)
            XCTFail("expected balanceNotEnough")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }

        maximum = nil
        do {
            _ = try await prepare(executor, .platformToPlatform, amount: amount)
            XCTFail("expected balanceUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceUnavailable)
        }

        maximum = amount
        _ = try await prepare(executor, .platformToPlatform, amount: amount)
    }

    /// A transfer Max is asked for its recipient with the smallest amount Platform credits, or one credit where that
    /// cannot be read; a refusal without a maximum is no Max at all, and a preflight that threw is no answer.
    func testAPlatformTransferMaxIsTheSDKMaximumForTheRecipient() async {
        var asked: [String] = []
        var answer: PlatformWithdrawalAmountCheck? = .answer(1, canWithdraw: false, reason: "Below the minimum",
                                                             maxCredits: 4_000_500)
        let funding = LivePlatformSendFunding(
            fundingCandidates: FakeFundingCandidates(), withdrawalPreflight: { _ in nil },
            transferPreflight: { asked.append("\($0) \($1)"); return answer })
        let max = await funding.transferMaxProbe(destination: "recipient").maxDuffs
        XCTAssertEqual(max, 4_000)
        XCTAssertEqual(asked, ["recipient 500000"])
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        _ = await funding.transferMaxProbe(destination: "recipient")
        XCTAssertEqual(asked.last, "recipient 1")
        answer = .answer(1, canWithdraw: false, reason: "Only dust")
        let none = await funding.transferMaxProbe(destination: "recipient").maxDuffs
        XCTAssertEqual(none, 0)
        answer = nil
        let threw = await funding.transferMaxProbe(destination: "recipient")
        XCTAssertEqual(threw, .failed)
    }

    /// The capacity already took the reserve off in credits, so its Max prepares even where the balance in duffs less
    /// the reserve rounded up is one duff short; above the capacity nothing does.
    func testAPlatformToShieldedMaxIsHeldToTheCapacityNotTheDuffAggregate() async throws {
        // 1_000_000.500 duffs of credits, a reserve of 100_300.300 duffs: the Max is 899_700 duffs.
        fees.estimate = .fee(100_301)
        balances.spendable = 1_000_000
        platformFunding.capacity = PlatformShieldCapacity(
            canShield: true, accountBalanceCredits: 1_000_000_500, usableBalanceCredits: 1_000_000_500,
            feeReserveCredits: 100_300_300, maxShieldableCredits: 899_700_200)
        let prepared = try await prepare(makeExecutor(), .platformToShielded, amount: 899_700, isMax: true)
        XCTAssertEqual(prepared.fee, 100_301)
        XCTAssertFalse(balances.reads.contains(.platform))
        await assertPrepareThrows(.platformToShielded, .balanceNotEnough, amount: 899_701)
        platformFunding.capacity = nil
        await assertPrepareThrows(.platformToShielded, .balanceUnavailable, amount: 899_700)
    }

    func testPlatformToIdentityTheTopUpCannotFundTheAmountIsBalanceNotEnoughAtPrepare() async {
        balances.spendable = Self.amount * 10
        platformFunding.identity = .notFundable
        await assertPrepareThrows(.platformToIdentity, .balanceNotEnough)
        XCTAssertEqual(platformFunding.identityAmounts, [Self.amount])
    }

    func testPlatformToIdentityWithoutAddressesIsBalanceUnavailable() async {
        balances.spendable = Self.amount * 10
        platformFunding.identity = .unknown
        await assertPrepareThrows(.platformToIdentity, .balanceUnavailable)
    }

    func testPlatformToIdentityTheTopUpCanFundPrepares() async throws {
        balances.spendable = Self.amount * 10
        _ = try await prepare(makeExecutor(), .platformToIdentity)
        XCTAssertEqual(platformFunding.identityAmounts, [Self.amount])
    }

    /// The estimate counts 41,500 duffs of fee, the top-up reserves 200,000: a balance between the two passes the
    /// aggregate check and is refused by the top-up's own planning.
    func testPlatformToIdentityBalanceBetweenTheEstimateAndTheHeadroomIsRefusedAtPrepare() async throws {
        let amount: UInt64 = 1_000_000
        fees.estimate = .fee(41_500)
        let candidates = FakeFundingCandidates()
        let funding = LivePlatformSendFunding(fundingCandidates: candidates, withdrawalPreflight: { _ in nil })
        let executor = ExternalSendExecutor(
            standardSend: standard, paymentRequestSend: paymentRequest, twoStep: twoStep, creditsSend: credits,
            identityTopUp: identityTopUp, identityCredits: identityCredits, fees: fees, balances: balances,
            drainPreview: drainPreview, platformFunding: funding, prompt: prompt,
            logOutcome: { [unowned self] in logged.append($0); loggedLines.append($1) })
        func row(_ duffs: UInt64) -> [PlatformPaymentIdentityFundingPolicy.Candidate] {
            [.init(addressType: 0, hash: Data(repeating: 1, count: 20), balance: duffs * 1000)]
        }

        balances.spendable = amount + 100_000
        candidates.candidates = row(amount + 100_000)
        do {
            _ = try await prepare(executor, .platformToIdentity, amount: amount)
            XCTFail("expected balanceNotEnough")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }

        balances.spendable = amount + 200_000
        candidates.candidates = row(amount + 200_000)
        _ = try await prepare(executor, .platformToIdentity, amount: amount)
    }

    /// A Platform to Core withdrawal pays exactly the amount and the SDK picks the addresses (#1606), so prepare asks
    /// the SDK's preflight about that amount, in credits: its refusal is not enough balance, no answer is unavailable.
    func testPlatformToCorePrepareAsksTheSDKPreflightAboutTheAmount() async throws {
        let amount: UInt64 = 1_000_000
        fees.estimate = .fee(41_500)
        balances.spendable = 2 * amount
        var answer: PlatformWithdrawalAmountCheck? = .answer(amount * 1000, canWithdraw: false)
        var asked: [UInt64] = []
        let funding = LivePlatformSendFunding(
            fundingCandidates: FakeFundingCandidates(), withdrawalPreflight: { asked.append($0); return answer })
        let executor = ExternalSendExecutor(
            standardSend: standard, paymentRequestSend: paymentRequest, twoStep: twoStep, creditsSend: credits,
            identityTopUp: identityTopUp, identityCredits: identityCredits, fees: fees, balances: balances,
            drainPreview: drainPreview, platformFunding: funding, prompt: prompt,
            logOutcome: { [unowned self] in logged.append($0); loggedLines.append($1) })

        do {
            _ = try await prepare(executor, .platformToCore, amount: amount)
            XCTFail("expected balanceNotEnough")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }

        answer = .answer(amount * 1000, canWithdraw: true, maxCredits: 2 * amount * 1000)
        _ = try await prepare(executor, .platformToCore, amount: amount)

        answer = nil
        do {
            _ = try await prepare(executor, .platformToCore, amount: amount)
            XCTFail("expected balanceUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceUnavailable)
        }
        XCTAssertEqual(asked, [amount * 1000, amount * 1000, amount * 1000])
    }

    /// Max is the SDK's maximum, asked with one credit and no cached balance (a deposit can be on chain before the
    /// cache records it), and a refusal without a maximum is no Max at all.
    func testPlatformToCoreMaxIsTheSDKMaximum() async {
        var asked: [UInt64] = []
        var answer: PlatformWithdrawalAmountCheck? = .answer(1, canWithdraw: false, reason: "Below the minimum",
                                                             maxCredits: 4_000_500)
        let funding = LivePlatformSendFunding(
            fundingCandidates: FakeFundingCandidates(),
            withdrawalPreflight: { asked.append($0); return answer })

        let max = await funding.withdrawalMaxProbe().maxDuffs
        XCTAssertEqual(max, 4_000)
        XCTAssertEqual(asked, [1])

        answer = .answer(1, canWithdraw: false, reason: "Only dust")
        let none = await funding.withdrawalMaxProbe().maxDuffs
        XCTAssertEqual(none, 0)
        let probe = await funding.withdrawalMaxProbe()
        XCTAssertEqual(probe, .answered(.answer(1, canWithdraw: false, reason: "Only dust")),
                       "the probe keeps the SDK's reason for Send to show")

        answer = nil
        let threw = await funding.withdrawalMaxProbe()
        XCTAssertEqual(threw, .failed)
    }

    /// The SDK's refusal of an amount is kept whole, with its reason and range, so Send can say why; only a
    /// preflight that threw is unknown.
    func testPlatformToCoreFundingKeepsTheSDKsAnswerWhole() async {
        let refusal = PlatformWithdrawalAmountCheck.answer(
            7_000, canWithdraw: false, reason: "Could not reach a node", minCredits: 5_000, maxCredits: 9_000)
        var answer: PlatformWithdrawalAmountCheck? = refusal
        let funding = LivePlatformSendFunding(
            fundingCandidates: FakeFundingCandidates(), withdrawalPreflight: { _ in answer })
        let recipient = destination(for: .platformToCore)
        let refused = await funding.sdkCheck(route: .platformToCore, destination: recipient, amountDuffs: 7)
        XCTAssertEqual(refused, .withdrawal(refusal))
        answer = nil
        let unknown = await funding.sdkCheck(route: .platformToCore, destination: recipient, amountDuffs: 7)
        XCTAssertEqual(unknown, .unknown)
    }

    func testTwoStepFeeUnavailableBlocksConfirm() async {
        fees.estimate = .unavailable
        for route in twoStepRoutes {
            await assertPrepareThrows(route, .feeUnavailable)
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    func testTwoStepBindingFeeNoLongerFittingIsBalanceNotEnough() async {
        balances.spendable = Self.amount + Self.twoStepFee - 1
        for route in twoStepRoutes {
            await assertPrepareThrows(route, .balanceNotEnough)
        }
        XCTAssertEqual(balances.reads, twoStepRoutes.map { _ in .core })
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    func testTwoStepBindingFeeExactlyFittingTheBalancePrepares() async throws {
        balances.spendable = Self.amount + Self.twoStepFee
        let executor = makeExecutor()
        for route in twoStepRoutes {
            _ = try await prepare(executor, route)
        }
    }

    /// The binding fee includes the asset lock's L1 miner fee, so amount + Platform fee alone is not enough.
    func testTwoStepAmountPlusPlatformFeeFittingButNotTheL1MinerFeeIsBalanceNotEnough() async {
        let minerFee: UInt64 = 2_250
        fees.estimate = .fee(Self.twoStepFee + minerFee, assetLockMinerFee: minerFee)
        balances.spendable = Self.amount + Self.twoStepFee
        for route in twoStepRoutes {
            await assertPrepareThrows(route, .balanceNotEnough)
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// The seam gets the fee without the L1 miner fee: the Core → Shielded lock carries the amount plus that reserve,
    /// and the Core transaction pays its miners on top, never out of the lock.
    func testTwoStepSeamGetsTheBindingFeeWithoutTheAssetLockMinerFee() async throws {
        let minerFee: UInt64 = 2_250
        fees.estimate = .fee(Self.twoStepFee + minerFee, assetLockMinerFee: minerFee)
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let prepared = try await prepare(executor, route)
            XCTAssertEqual(prepared.fee, Self.twoStepFee + minerFee, "Confirm shows the whole fee for \(route)")
            _ = await confirmSend(executor, prepared)
        }
        XCTAssertEqual(twoStep.runs.map(\.fee), twoStepRoutes.map { _ in Self.twoStepFee })
    }

    /// Coin selection refuses before any asset lock exists, and Rust classes it not sent: nothing left the wallet, so
    /// the holder can retry. The same refusal unclassified proves nothing: in progress.
    func testTwoStepInsufficientFundsBeforeTheLockIsNotSent() async throws {
        let executor = makeExecutor()
        let refusals: [(PlatformPaymentClass?) -> PlatformWalletError] = [
            { .assetLockInsufficientFunds("available 1, required 2", payment: $0) },
            { .coreInsufficientFunds("short", payment: $0) },
            { .noSelectableInputs("none", payment: $0) },
            { .assetLockTooManyInputs("too many", payment: $0) },
        ]
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        for make in refusals {
            twoStep.result = .failed(make(notSent), assetLockRecorded: false)
            let outcome = await confirmSend(executor, try await prepare(executor, .coreToShielded))
            XCTAssertTrue(isNotSent(outcome, "failed"), "\(make(notSent)): \(outcome)")
            twoStep.result = .failed(make(nil), assetLockRecorded: false)
            let unclassified = await confirmSend(executor, try await prepare(executor, .coreToShielded))
            guard case .inFlight = unclassified else { return XCTFail("\(make(nil)): \(unclassified)") }
        }
    }

    /// `topUpIdentityWithFunding` reports no outpoint; a refusal of coin selection Rust classes not sent, or the
    /// app's own input-limit refusal, proves no lock was built (`SpendFailureProof.sentNothing` after the spend call).
    /// Unclassified, the same refusal proves nothing.
    func testIdentityTopUpFromCoreClassifiesItsFailureByType() {
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let beforeLock: [Error] = [
            PlatformWalletError.assetLockInsufficientFunds("x", payment: notSent),
            PlatformWalletError.coreInsufficientFunds("x", payment: notSent),
            PlatformWalletError.noSelectableInputs("x", payment: notSent),
            PlatformWalletError.assetLockTooManyInputs("x", payment: notSent),
            AssetLockInputLimit.TooManyInputsError(
                check: AssetLockInputLimit.Check(amountDuffs: 1, inputBudget: AssetLockInputPolicy.platformInputBudget))
        ]
        for error in beforeLock {
            XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(after: error), "\(error)")
        }
        let unknown: [Error] = [
            PlatformWalletError.transactionBroadcastRejected("x"), PlatformWalletError.walletOperation("x"),
            PlatformWalletError.assetLockInsufficientFunds("x"), PlatformWalletError.coreInsufficientFunds("x"),
            PlatformWalletError.noSelectableInputs("x"), PlatformWalletError.assetLockTooManyInputs("x"),
            NSError(domain: "unmapped", code: 1)
        ]
        for error in unknown {
            XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: error), "doubt is inFlight (ADR-0040): \(error)")
        }
    }

    /// Through the coordinators' wrappers too: a wrapped not-sent class or input-limit refusal has no lock. Only the
    /// top-up call's own bare invalid parameter is the minimum refusal; a wrapped one comes from another call.
    func testWrappedFailuresAreReadThroughTheWrapper() {
        typealias Wrap = ShieldedTransferCoordinator.CoordinatorError
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(
            after: Wrap.transferFailed(PlatformWalletError.walletOperation("x", payment: notSent))))
        XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(after: Wrap.transferFailed(AssetLockInputLimit.TooManyInputsError(
            check: AssetLockInputLimit.Check(amountDuffs: 1, inputBudget: 100)))))
        guard case .failed(let refusal, _) = LiveCoreTwoStepSend.identityTopUpFailure(
            after: Wrap.transferFailed(PlatformWalletError.invalidParameter("x"))) else { return XCTFail() }
        XCTAssertFalse(refusal is MinimumAmountRefusal)
    }

    /// The SDK's Platform to Shielded capacity refusal, after the shield call, proves nothing sent only by Rust's
    /// not-sent class: classed maybe sent, lock held or unclassified, the coordinator's verdict is "may have sent".
    func testAShieldCapacityRefusalProvesNothingSentOnlyByItsClass() {
        let held = PlatformPaymentClass(
            delivery: .lockHeld(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!), isRetryable: false)
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        let cases: [(PlatformWalletError, Bool)] = [
            (.shieldedInsufficientBalance("x"), false),
            (.shieldedInsufficientBalance("x", payment: .maybeSent), false),
            (.shieldedInsufficientBalance("x", payment: held), false),
            (.shieldedInsufficientBalance("x", payment: notSent), true),
        ]
        for (refusal, sentNothing) in cases {
            XCTAssertEqual(SpendFailureProof.sentNothing(refusal, afterSpendCall: true), sentNothing, "\(refusal)")
            XCTAssertEqual(ShieldedTransferCoordinator.failureProvesNothingSent(
                ShieldedTransferCoordinator.CoordinatorError.platformShieldCapacityChanged(maxShieldableCredits: nil),
                spendCalled: true, lockHeld: false,
                proven: SpendFailureProof.sentNothing(refusal, afterSpendCall: true)), sentNothing, "\(refusal)")
        }
    }

    /// The SDK's invalid-parameter refusal of a Core top-up is its minimum-amount check only when Rust classes it not
    /// sent; classed maybe sent, or unclassified (proves nothing), a lock may exist and it is not the minimum refusal.
    func testAnInvalidParameterClassedMaybeSentIsNotTheMinimumRefusal() {
        guard case .failed(let refusal, let recorded) = LiveCoreTwoStepSend.identityTopUpFailure(
            after: PlatformWalletError.invalidParameter(
                "x", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))) else { return XCTFail() }
        XCTAssertTrue(refusal is MinimumAmountRefusal)
        XCTAssertFalse(recorded)
        for payment in [PlatformPaymentClass.maybeSent, nil] as [PlatformPaymentClass?] {
            guard case .failed(let error, let mayExist) = LiveCoreTwoStepSend.identityTopUpFailure(
                after: PlatformWalletError.invalidParameter("x", payment: payment)) else { return XCTFail() }
            XCTAssertFalse(error is MinimumAmountRefusal, "\(String(describing: payment))")
            XCTAssertTrue(mayExist, "\(String(describing: payment))")
        }
    }

    /// The wallet's class decides first, through the coordinators' wrappers too: a coin-selection refusal classed
    /// maybe sent (a resumed tracked lock) may have a lock, also after `mappingRefusal`; any failure classed not sent
    /// has none.
    func testAWalletClassDecidesWhetherALockMayExist() async {
        let resumed = PlatformWalletError.assetLockTooManyInputs("x", payment: .maybeSent)
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: resumed))
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: ShieldedTransferCoordinator.CoordinatorError.transferFailed(resumed)))
        do {
            _ = try await AssetLockInputLimit.mappingRefusal(.drain(inputBudget: 100)) { () async throws -> Int in
                throw resumed
            }
            XCTFail("expected the refusal")
        } catch {
            guard case .failed(_, let mayExist) = LiveCoreTwoStepSend.identityTopUpFailure(after: error) else {
                return XCTFail()
            }
            XCTAssertTrue(mayExist, "the route's input-limit mapping keeps the class")
            guard case .inFlight = SendOutcome(error: error) else { return XCTFail("a Retry could fund a second lock") }
        }
        XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(
            after: PlatformWalletError.walletOperation("x", payment: PlatformPaymentClass(delivery: .notSent,
                                                                                          isRetryable: true))))
    }

    /// A held lock goes on only by resuming it: a lock exists whatever the case, and an invalid parameter under it is
    /// not the minimum refusal.
    func testAHeldLockMayExistAndIsNotTheMinimumRefusal() {
        let held = PlatformPaymentClass(
            delivery: .lockHeld(AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xab, count: 36))!), isRetryable: false)
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: PlatformWalletError.assetLockTooManyInputs("x", payment: held)))
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: PlatformWalletError.noSelectableInputs("x", payment: held)))
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: ShieldedTransferCoordinator.CoordinatorError.transferFailed(
            PlatformWalletError.walletOperation("x", payment: held))))
        guard case .failed(let error, let mayExist) = LiveCoreTwoStepSend.identityTopUpFailure(
            after: PlatformWalletError.invalidParameter("x", payment: held)) else { return XCTFail() }
        XCTAssertFalse(error is MinimumAmountRefusal)
        XCTAssertTrue(mayExist)
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        guard case .failed(let refusal, let recorded) = LiveCoreTwoStepSend.identityTopUpFailure(
            after: PlatformWalletError.invalidParameter("x", payment: notSent)) else { return XCTFail() }
        XCTAssertTrue(refusal is MinimumAmountRefusal, "the top-up's own refusal classed not sent")
        XCTAssertFalse(recorded)
    }

    /// The SDK applies its minimum to the lock, the amount plus the Platform fee it carries: with the live fee policy
    /// a top-up of one duff is sent, and the lock it asks for meets the minimum.
    func testASmallCoreToIdentityTopUpWhoseLockMeetsTheMinimumIsSent() async throws {
        let platformFee = ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs
        let minerFee: UInt64 = 2_250
        fees.estimate = .fee(platformFee + minerFee, assetLockMinerFee: minerFee)
        let executor = makeExecutor()

        _ = await confirmSend(executor, try await prepare(executor, .coreToIdentity, amount: 1))

        let run = try XCTUnwrap(twoStep.runs.last)
        XCTAssertEqual(run.amount, 1)
        let lock = try XCTUnwrap(LiveCoreTwoStepSend.identityTopUpLockDuffs(amountDuffs: run.amount, platformFeeDuffs: run.fee))
        XCTAssertGreaterThanOrEqual(lock, DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs)
    }

    /// The minimum is what the Platform fee leaves of the SDK's minimum on the lock, and at least one duff.
    func testTheCoreTopUpAmountMinimumIsTheLockMinimumLessThePlatformFee() {
        let minimum = DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs
        XCTAssertEqual(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(), 1, "the live fee is the whole minimum")
        XCTAssertEqual(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(platformFeeDuffs: 0), minimum)
        XCTAssertEqual(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(platformFeeDuffs: 500), minimum - 500)
        XCTAssertEqual(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(platformFeeDuffs: minimum + 1), 1)
    }

    /// A lock below the SDK's minimum (here a fee estimate that carries no Platform fee) is refused before any lock is
    /// built.
    func testCoreToIdentityBelowTheTopUpMinimumIsNotSentAndNeverReachesTheSeam() async throws {
        fees.estimate = .fee(2_250, assetLockMinerFee: 2_250)
        let executor = makeExecutor()
        let outcome = await confirmSend(executor, try await prepare(executor, .coreToIdentity, amount: 50_499))
        XCTAssertTrue(isNotSent(outcome, "belowMinimum"), "\(outcome)")
        XCTAssertTrue(twoStep.runs.isEmpty, "no asset lock is started")

        _ = await confirmSend(executor, try await prepare(executor, .coreToIdentity, amount: 50_500))
        XCTAssertEqual(twoStep.runs.map(\.amount), [50_500], "the minimum itself is sent")
    }

    /// The top-up's minimum refusal reads as below the minimum only when Rust classes it not sent. The FFI raises it
    /// without a class today (`identity_top_up.rs`: `PlatformWalletFFIResult::err`), which proves nothing: it reads as
    /// a possible lock, in progress. Send's own minimum check (`testCoreToIdentityBelowTheTopUpMinimum…`) keeps such
    /// an amount from reaching the SDK.
    func testIdentityTopUpFromCoreInvalidParameterIsNotSentNotInFlight() async throws {
        let unclassified = PlatformWalletError.invalidParameter(
            "`amount_duffs` is below the minimum top-up asset-lock balance")
        XCTAssertTrue(LiveCoreTwoStepSend.lockMayExist(after: unclassified), "the SDK's contract: no class, no proof")
        let refusal = PlatformWalletError.invalidParameter(
            "`amount_duffs` is below the minimum top-up asset-lock balance",
            payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(after: refusal))

        let executor = makeExecutor()
        twoStep.result = LiveCoreTwoStepSend.identityTopUpFailure(after: refusal)
        let outcome = await confirmSend(executor, try await prepare(executor, .coreToIdentity))
        XCTAssertTrue(isNotSent(outcome, "belowMinimum"), "\(outcome)")
    }

    func testRetryAfterFeeUnavailableAsksOnConfirmsSendEvenInAnAuthenticatedSession() async throws {
        let executor = makeExecutor()
        prompt.didAuthenticate = true
        fees.estimate = .unavailable
        do {
            _ = try await prepare(executor, .coreToShielded)
            XCTFail("expected feeUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .feeUnavailable)
        }

        fees.estimate = .fee(Self.twoStepFee)
        let prepared = try await prepare(executor, .coreToShielded)
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "neither preparation asks")
        await assertAuthorized(executor, prepared)

        XCTAssertEqual(prompt.spendAmounts.count, 1, "no session reuse: Confirm's Send asks")
    }

    func testTwoStepUnreadableBalanceBlocksConfirm() async {
        balances.spendable = nil
        for route in twoStepRoutes {
            await assertPrepareThrows(route, .balanceUnavailable)
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    // MARK: - Two-step routes: send and outcomes (Flow 2, ADR-0040)

    func testTwoStepSendRunsTheFrozenPreparedRouteInsidePreauthorized() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let prepared = try await prepare(executor, route)

            _ = await confirmSend(executor, prepared)
        }

        XCTAssertEqual(twoStep.runs.map(\.route), twoStepRoutes)
        for (index, route) in twoStepRoutes.enumerated() {
            XCTAssertEqual(twoStep.runs[index].destination, destination(for: route))
            XCTAssertEqual(twoStep.runs[index].amount, Self.amount)
            XCTAssertEqual(twoStep.runs[index].fee, Self.twoStepFee, "the lock carries the fee Confirm showed")
        }
        XCTAssertEqual(twoStep.sawPreauthorized, twoStepRoutes.map { _ in true },
                       "the user authenticated on Confirm's Send; the seam must not prompt again")
        XCTAssertEqual(prompt.spendAmounts.count, twoStepRoutes.count, "one prompt per send, on Confirm's Send")
    }

    func testTwoStepConfirmedIsSent() async throws {
        twoStep.result = .completed
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isSent(outcome), "\(route): \(outcome)")
        }
        XCTAssertEqual(logged.count, twoStepRoutes.count)
        XCTAssertTrue(logged.allSatisfy(isSent))
    }

    func testTwoStepSecondStepPendingIsInFlight() async throws {
        twoStep.result = .unconfirmed
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isInFlight(outcome), "\(route): \(outcome)")
        }
        XCTAssertTrue(logged.allSatisfy(isInFlight))
    }

    func testTwoStepFailureAfterTheAssetLockWasRecordedIsInFlightEvenForAPreBroadcastError() async throws {
        twoStep.result = .failed(CoordinatorError.noWallet, assetLockRecorded: true)
        let executor = makeExecutor()
        for route in twoStepRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isInFlight(outcome), "the money left; recovery finishes it. \(route): \(outcome)")
        }
    }

    /// A lock the coordinator recorded is reported with its outpoint, so the user can finish it; nothing else changes.
    func testTwoStepFailureWithAHeldLockIsLockHeldWithThatLock() async throws {
        twoStep.result = .lockHeld(Self.heldLock, after: PlatformWalletError.transactionBroadcastUnconfirmed("raw"))
        let executor = makeExecutor()
        for route in [SendRoute.coreToShielded, .coreToIdentity] {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            guard case .lockHeld(let lock) = outcome else { return XCTFail("\(route): \(outcome)") }
            XCTAssertEqual(lock, Self.heldLock, "\(route)")
        }
        XCTAssertEqual(logged.count, 2)
        XCTAssertTrue(logged.allSatisfy { if case .lockHeld = $0 { return true } else { return false } })
    }

    func testTwoStepFailureBeforeBroadcastIsNotSentWithTheMappedReason() async throws {
        let executor = makeExecutor()
        let cases: [(Error, String)] = [
            (CoordinatorError.noWallet, "failed"),
            (CoordinatorError.authCancelled, "failed"),
            // A Max drain whose quote moved before it was prepared is a Max not confirmed at send.
            (CoordinatorError.drainBalanceChanged, "balanceChanged"),
            // Whatever stopped a Core to Shielded transfer before its lock call left nothing sent; only reasons true
            // before anything was built are kept.
            (TransferStoppedBeforeLock(underlying: CoreShieldedDrainService.ServiceError.requiresSync), "failed"),
            (TransferStoppedBeforeLock(underlying: NSError(domain: "preview", code: 1)), "failed"),
            (TransferStoppedBeforeLock(underlying: CoordinatorError.transferFailed(
                SenderError.transactionRejected(txid: "t", reason: "r"))), "failed"),
            (TransferStoppedBeforeLock(underlying: CoreShieldedDrainFileStore.StoreError.pendingOperation),
             "earlierPaymentPending"),
            (TransferStoppedBeforeLock(underlying: CoordinatorError.drainBalanceChanged), "balanceChanged"),
            (TransferStoppedBeforeLock(underlying: CoordinatorError.shieldedSweepWaiting(1)), "earlierPaymentPending"),
            (TransferStoppedBeforeLock(underlying: CoordinatorError.walletReloading), "failed"),
            (CoordinatorError.walletReloading, "failed"),
            (CoordinatorError.transferFailed(SenderError.transactionRejected(txid: "t", reason: "r")), "rejected"),
            (SenderError.walletNotReady("syncing"), "failed")
        ]
        for (error, reason) in cases {
            twoStep.result = .failed(error, assetLockRecorded: false)
            let outcome = await confirmSend(executor, try await prepare(executor, .coreToShielded))
            XCTAssertTrue(isNotSent(outcome, reason), "\(error): \(outcome)")
            XCTAssertTrue(logged.last.map { isNotSent($0, reason) } ?? false)
        }
        XCTAssertEqual(logged.count, cases.count)
    }

    func testTwoStepUnprovenFailureIsInFlight() async throws {
        twoStep.result = .failed(NSError(domain: "unmapped", code: 1), assetLockRecorded: false)
        let executor = makeExecutor()

        let outcome = await confirmSend(executor, try await prepare(executor, .coreToShielded))

        XCTAssertTrue(isInFlight(outcome), "any doubt is inFlight (ADR-0040): \(outcome)")
    }

    func testTwoStepDiscardStartsNoAssetLock() async throws {
        let executor = makeExecutor()
        for route in twoStepRoutes {
            executor.discard(try await prepare(executor, route))
        }

        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(logged.isEmpty)
    }

    // MARK: - Shielded and Platform sources: the PIN on Confirm's Send (ADR-0093)

    private func source(of route: SendRoute) -> SendSource {
        shieldedCoordinatorRoutes.contains(route) ? .shielded : .platform
    }

    func testCreditSourceARefusedPromptOnConfirmsSendSendsNothing() async throws {
        await assertARefusedPromptSendsNothing(creditRoutes)
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
    }

    func testCreditSourceAsksForTheWholeDebitThroughTheGateAndNeverTouchesTheStandardSeam() async throws {
        let executor = makeExecutor()
        var debits: [UInt64] = []
        for route in creditRoutes {
            let prepared = try await prepare(executor, route)
            XCTAssertEqual(prompt.spendAmounts.count, debits.count, "\(route): Continue asks for no PIN")
            await assertAuthorized(executor, prepared)
            debits.append(prepared.amount + prepared.fee)
            _ = await executor.send(prepared)
            XCTAssertEqual(prompt.spendAmounts.count, debits.count, "\(route): send asks nothing more")
        }

        XCTAssertEqual(prompt.spendAmounts, debits, "the amount plus the fee Confirm showed")
        XCTAssertTrue(standard.prepareCalls.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    // MARK: - Shielded and Platform sources: prepare

    func testCreditSourcePrepareFreezesTheBindingFeeForTheExactAmountAndSpendsNothing() async throws {
        let executor = makeExecutor()
        // Platform to Core's and to a Platform address's fee is its SDK preflight's
        // (`testPlatformToCorePreparationTakesItsFeeAndVerdictFromOnePreflight`,
        // `testAPlatformTransferIsPricedAndHeldToTheSDKsReserve`), a Shielded source's its SDK plan's (`testShieldedSpendPreparesThePlansExactFeeOnEveryRoute`).
        let estimated = estimatedCreditRoutes.filter { !$0.isDecidedBySDKPreflight }
        for route in estimated {
            fees.estimate = .fee(Self.twoStepFee + UInt64(fees.calls.count))
            let prepared = try await prepare(executor, route)

            XCTAssertEqual(prepared.route, route)
            XCTAssertEqual(prepared.amount, Self.amount)
            XCTAssertEqual(prepared.fee, Self.twoStepFee + UInt64(fees.calls.count - 1), "\(route)")
        }
        XCTAssertEqual(fees.calls.map(\.route), estimated)
        XCTAssertEqual(fees.calls.map(\.amount), estimated.map { _ in Self.amount })
        XCTAssertTrue(credits.runs.isEmpty, "prepare never spends")
        XCTAssertTrue(identityTopUp.runs.isEmpty, "prepare never spends")
        XCTAssertTrue(logged.isEmpty)
    }

    func testCreditSourceFeeUnavailableBlocksConfirm() async {
        fees.estimate = .unavailable
        // The routes the SDK's preflight prices: an accepted answer without a fee.
        platformFunding.withdrawal = .withdrawal(.answer(Self.amount * 1000, canWithdraw: true, feeCredits: 0))
        platformFunding.transfer = platformFunding.withdrawal
        for route in estimatedCreditRoutes {
            await assertPrepareThrows(route, .feeUnavailable)
        }
        XCTAssertTrue(credits.runs.isEmpty)
    }

    func testCreditSourceBalanceIsReadFromTheRoutesOwnSource() async throws {
        let executor = makeExecutor()
        for route in creditRoutes {
            _ = try await prepare(executor, route)
        }

        XCTAssertEqual(balances.reads, aggregateCheckedCreditRoutes.map(source(of:)),
                       "the re-check counts the Platform balance, never Core; the routes the SDK decides ask it instead")
    }

    func testCreditSourceBindingFeeNoLongerFittingIsBalanceNotEnough() async {
        balances.spendable = Self.amount + Self.twoStepFee - 1
        for route in aggregateCheckedCreditRoutes {
            await assertPrepareThrows(route, .balanceNotEnough)
        }
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
    }

    func testCreditSourceBindingFeeExactlyFittingTheBalancePrepares() async throws {
        balances.spendable = Self.amount + Self.twoStepFee
        let executor = makeExecutor()
        for route in creditRoutes {
            _ = try await prepare(executor, route)
        }
    }

    func testCreditSourceUnreadableBalanceBlocksConfirm() async {
        balances.spendable = nil
        for route in aggregateCheckedCreditRoutes {
            await assertPrepareThrows(route, .balanceUnavailable)
        }
        XCTAssertTrue(credits.runs.isEmpty)
    }

    func testCreditSourceRetryAfterFeeUnavailableAsksOnConfirmsSend() async throws {
        let executor = makeExecutor()
        prompt.didAuthenticate = true
        platformFunding.withdrawal = .withdrawal(.answer(Self.amount * 1000, canWithdraw: true, feeCredits: 0))
        do {
            _ = try await prepare(executor, .platformToCore)
            XCTFail("expected feeUnavailable")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .feeUnavailable)
        }

        platformFunding.withdrawal = .fundable
        let prepared = try await prepare(executor, .platformToCore)
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "neither preparation asks")
        await assertAuthorized(executor, prepared)

        XCTAssertEqual(prompt.spendAmounts.count, 1, "no session reuse: Confirm's Send asks")
    }

    // MARK: - Shielded and Platform sources: send

    func testCoordinatorRoutesSendRunsTheFrozenPreparedRouteInsidePreauthorized() async throws {
        let executor = makeExecutor()
        for route in coordinatorRoutes {
            _ = await confirmSend(executor, try await prepare(executor, route))
        }

        XCTAssertEqual(credits.runs.map(\.route), coordinatorRoutes)
        for (index, route) in coordinatorRoutes.enumerated() {
            XCTAssertEqual(credits.runs[index].destination, destination(for: route))
            XCTAssertEqual(credits.runs[index].amount, Self.amount)
            // A Shielded withdrawal to Core carries the Core fee on top of the amount, in the fee Confirm showed.
            let fee = route == .shieldedToCore ? Self.twoStepFee + WithdrawalCoreFee.feeDuffs : Self.twoStepFee
            XCTAssertEqual(credits.runs[index].fee, fee, "the run carries the fee Confirm showed: \(route)")
        }
        XCTAssertEqual(credits.sawPreauthorized, coordinatorRoutes.map { _ in true },
                       "the user authenticated on Confirm's Send; the coordinator must not prompt again")
        XCTAssertTrue(identityTopUp.runs.isEmpty, "only Identity destinations use the identity top-up")
        XCTAssertEqual(prompt.spendAmounts.count, coordinatorRoutes.count, "one prompt per send, on Confirm's Send")
    }

    func testIdentityDestinationRoutesSendThroughTheIdentityTopUpInsidePreauthorized() async throws {
        let executor = makeExecutor()
        for route in identityTopUpRoutes {
            _ = await confirmSend(executor, try await prepare(executor, route))
        }

        XCTAssertEqual(identityTopUp.runs.map(\.route), identityTopUpRoutes)
        for (index, route) in identityTopUpRoutes.enumerated() {
            XCTAssertEqual(identityTopUp.runs[index].destination, destination(for: route))
            XCTAssertEqual(identityTopUp.runs[index].amount, Self.amount)
            XCTAssertEqual(identityTopUp.runs[index].fee, Self.twoStepFee)
        }
        XCTAssertEqual(identityTopUp.sawPreauthorized, identityTopUpRoutes.map { _ in true })
        XCTAssertTrue(credits.runs.isEmpty, "never the coordinator seam")
    }

    /// The identity routes hand History's row the owner Confirm's read gave at preparation; the executor reads none
    /// of its own.
    func testTheIdentityRoutesPassTheOwnerConfirmGave() async throws {
        scriptIdentity()
        let walletId = Data(repeating: 9, count: 32)
        let executor = makeExecutor()
        _ = await confirmSend(executor, try await executor.prepare(
            route: .platformToIdentity, destination: destination(for: .platformToIdentity), amount: Self.amount,
            isMax: false, sweepCredits: nil, destinationOwner: .spendingWallet(walletId)))
        _ = await confirmSend(executor, try await executor.prepare(
            route: .identityToIdentity, destination: destination(for: .identityToIdentity),
            amount: Self.identityAmount, isMax: false, sweepCredits: nil, destinationOwner: .someoneElse))
        XCTAssertEqual(identityTopUp.owners, [.spendingWallet(walletId)])
        XCTAssertEqual(identityCredits.owners, [.someoneElse])
    }

    func testCreditSourceCompletedIsSentOncePerRoute() async throws {
        let executor = makeExecutor()
        for route in creditRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isSent(outcome), "\(route): \(outcome)")
        }
        XCTAssertEqual(logged.count, creditRoutes.count)
        XCTAssertTrue(logged.allSatisfy(isSent))
    }

    /// The app's minimum withdrawal (`min_withdrawal_amount`, 1000 duffs for the recipient) applies to a
    /// shielded withdrawal to Core: below it the send is refused before anything is built. Platform to Core has no app
    /// floor (the SDK decides it), and an Identity source is checked where its credits are spent.
    func testWithdrawalToCoreBelowTheNetworkMinimumIsNotSentBelowMinimum() async throws {
        let minimumDuffs = IdentityWithdrawViewModel.minimumWithdrawalCredits / 1000
        let executor = makeExecutor()
        // Preparation refuses it, typed or the exact sweep credits of a Max; Send re-checks or re-plans.
        for isMax in [false, true] {
            await assertPrepareThrows(.shieldedToCore, .balanceNotEnough, amount: minimumDuffs - 1, isMax: isMax)
        }
        // Dispatch still refuses one built outside preparation.
        let below = PreparedExternalSend(route: .shieldedToCore, amount: minimumDuffs - 1, fee: 1, isMax: false,
                                         plan: .routed(destination: destination(for: .shieldedToCore)))
        let outcome = await confirmSend(executor, below)
        XCTAssertTrue(isNotSent(outcome, "belowMinimum"), "\(outcome)")
        XCTAssertTrue(credits.runs.isEmpty, "nothing reaches the seam")

        _ = await confirmSend(executor, try await prepare(executor, .shieldedToCore, amount: minimumDuffs))
        XCTAssertEqual(credits.runs.map(\.route), [.shieldedToCore], "the minimum itself is sent")
    }

    /// Platform to Core has no app floor: its minimum is the SDK's, which follows the network's protocol (1000 duffs
    /// before protocol 14), so the executor sends what the SDK's preflight accepted, 1000 to 1189 duffs included.
    func testPlatformToCoreHasNoAppFloorBelowTheSDKsMinimum() async throws {
        XCTAssertNil(ExternalSendExecutor.minimumWithdrawalCredits(.platformToCore))
        let executor = makeExecutor()
        for amount: UInt64 in [1_000, 1_189] {
            _ = await confirmSend(executor, try await prepare(executor, .platformToCore, amount: amount))
        }
        XCTAssertEqual(credits.runs.map(\.route), [.platformToCore, .platformToCore])
    }

    /// The Shielded spends to Shielded and Platform and Platform to Shielded take any amount above zero.
    func testCreditRoutesWithoutAMinimumTakeAnyAmount() async throws {
        let executor = makeExecutor()
        for route in [SendRoute.shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .platformToShielded] {
            _ = await confirmSend(executor, try await prepare(executor, route, amount: 1))
        }
        XCTAssertEqual(credits.runs.count, 4)
    }

    /// One table of route minimums (`routeMinimum`), with the consensus values of the pinned platform: Platform's
    /// `min_output_amount` (read from the SDK) on every payment to a Platform address, `min_identity_funding_amount`
    /// (200_000) on Platform to Identity, `min_identity_credit_transfer_amount` (100_000) on Identity to Identity and
    /// `min_withdrawal_amount` (1_000_000, for the recipient) on the Shielded and Identity withdrawals to Core. A
    /// minimum to a Platform address that cannot be read is unreadable, never none.
    func testEveryRouteMinimumComesFromTheOneTable() {
        typealias Minimum = ExternalSendExecutor.RouteMinimum
        let expected: [SendRoute: Minimum] = [
            .coreToCore: .credits(CoreTxConstants.minOutputAmount * 1000),
            .coreToIdentity: .credits(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs() * 1000),
            .coreToPlatform: .credits(500_000), .platformToPlatform: .credits(500_000),
            .identityToPlatform: .credits(500_000), .platformToIdentity: .credits(200_000),
            .identityToIdentity: .credits(100_000), .shieldedToCore: .credits(1_000_000),
            .identityToCore: .credits(1_000_000), .platformToCore: .none, .coreToShielded: .none,
            .shieldedToShielded: .none, .shieldedToContact: .none, .shieldedToPlatform: .none, .shieldedToIdentity: .none,
            .platformToShielded: .none
        ]
        for (route, minimum) in expected {
            XCTAssertEqual(ExternalSendExecutor.routeMinimum(route), minimum, "\(route)")
        }
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        for route in [SendRoute.coreToPlatform, .platformToPlatform] {
            XCTAssertEqual(ExternalSendExecutor.routeMinimum(route), .unreadable, "\(route)")
        }
        // The Identity send does not run the Platform address wallet: without it, the protocol's minimum stands.
        XCTAssertEqual(ExternalSendExecutor.routeMinimum(.identityToPlatform), .credits(500_000))
    }

    /// Below its route's minimum a payment to a Platform address, an identity top-up from Platform and an identity
    /// credit transfer are refused before the prompt and reach no seam; the minimum itself goes. An Identity source's
    /// amount is credits.
    func testTransfersBelowTheirRouteMinimumAreNotSent() async throws {
        let executor = makeExecutor()
        for (route, minimum) in [(SendRoute.platformToPlatform, UInt64(500)), (.platformToIdentity, 200)] {
            await assertRefusedBeforeThePrompt(
                executor, try await prepare(executor, route, amount: minimum - 1), "belowMinimum")
            _ = await confirmSend(executor, try await prepare(executor, route, amount: minimum))
        }
        XCTAssertEqual(credits.runs.map(\.route), [.platformToPlatform])
        XCTAssertEqual(identityTopUp.runs.count, 1)
        scriptIdentity()
        for (route, minimum) in [(SendRoute.identityToPlatform, UInt64(500_000)), (.identityToIdentity, 100_000)] {
            await assertRefusedBeforeThePrompt(
                executor, try await prepare(executor, route, amount: minimum - 1), "belowMinimum")
            _ = await confirmSend(executor, try await prepare(executor, route, amount: minimum))
        }
        XCTAssertEqual(identityCredits.runs.map(\.route), [.identityToPlatform, .identityToIdentity])
        // A minimum that cannot be read: preparation is Try again. Identity to Platform keeps the protocol's.
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        await assertPrepareThrows(.platformToPlatform, .feeUnavailable, amount: 1_000_000)
        await assertRefusedBeforeThePrompt(
            executor, try await prepare(executor, .identityToPlatform, amount: 499_999), "belowMinimum")
    }

    /// A failure before anything was broadcast is not sent with its reason: the coordinator's own refusals, and SDK
    /// refusals Rust classes not sent (an unclassified one proves nothing, `testCreditSourceUnprovenFailureIsInFlight`).
    func testCreditSourceFailureBeforeBroadcastIsNotSentWithTheMappedReason() async throws {
        let executor = makeExecutor()
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let cases: [(Error, String)] = [
            (CoordinatorError.shieldedBalanceUnavailable, "failed"),
            (CoordinatorError.authCancelled, "failed"),
            (CoordinatorError.shieldedSweepWaiting(1_000), "earlierPaymentPending"),
            (CoordinatorError.transferFailed(PlatformWalletError.transactionBroadcastRejected("r", payment: notSent)),
             "rejected"),
            (PlatformWalletError.signingKeyUnavailable("k", payment: notSent), "signingKeyUnavailable")
        ]
        for route in creditRoutes {
            let countBefore = logged.count
            for (error, reason) in cases {
                credits.result = .failed(error, handedOver: false)
                identityTopUp.result = .failed(error, handedOver: false)
                let outcome = await confirmSend(executor, try await prepare(executor, route))
                XCTAssertTrue(isNotSent(outcome, reason), "\(route) \(error): \(outcome)")
                XCTAssertTrue(logged.last.map { isNotSent($0, reason) } ?? false)
            }
            XCTAssertEqual(logged.count - countBefore, cases.count)
        }
    }

    func testCreditSourceCoordinatorAlreadyRunningIsNotSentFailedBeforeAnythingIsBuilt() async throws {
        credits.result = .notStarted
        identityTopUp.result = .notStarted
        let executor = makeExecutor()
        for route in creditRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isNotSent(outcome, "failed"), "beginTransfer refused: \(route): \(outcome)")
        }
        XCTAssertTrue(logged.allSatisfy { isNotSent($0, "failed") })
    }

    func testCreditSourceShieldedSpendUnconfirmedIsInFlightWithoutRetry() async throws {
        credits.result = .unconfirmed
        identityTopUp.result = .unconfirmed
        let executor = makeExecutor()
        for route in creditRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isInFlight(outcome), "\(route): \(outcome)")
        }
        XCTAssertTrue(logged.allSatisfy(isInFlight))
    }

    func testCreditSourcePlatformRejectionAfterHandoverIsInFlight() async throws {
        let afterHandover = CoordinatorError.transferFailed(PlatformWalletError.addressNonceMismatch("raw"))
        credits.result = .failed(afterHandover, handedOver: false)
        identityTopUp.result = .failed(afterHandover, handedOver: false)
        let executor = makeExecutor()
        for route in creditRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route))
            XCTAssertTrue(isInFlight(outcome), "a Platform rejection proves nothing: \(route): \(outcome)")
        }
    }

    func testCreditSourceUnprovenFailureIsInFlight() async throws {
        let unproven: [Error] = [
            NSError(domain: "unmapped", code: 1),
            // Unclassified SDK refusals prove nothing, whatever their case.
            CoordinatorError.transferFailed(PlatformWalletError.transactionBroadcastRejected("r")),
            PlatformWalletError.signingKeyUnavailable("k"),
        ]
        let executor = makeExecutor()
        for error in unproven {
            credits.result = .failed(error, handedOver: false)
            identityTopUp.result = .failed(error, handedOver: false)
            for route in creditRoutes {
                let outcome = await confirmSend(executor, try await prepare(executor, route))
                XCTAssertTrue(isInFlight(outcome), "any doubt is inFlight (ADR-0040): \(route) \(error): \(outcome)")
            }
        }
    }

    /// The top-up from Platform addresses refuses an identity the wallet does not manage before it builds the
    /// transition, and Rust classes it not sent, so nothing moved: Send failed with the reason, never the "Send in
    /// progress" Toast.
    func testPlatformToIdentityRefusedWithIdentityNotFoundIsNotSent() async throws {
        identityTopUp.result = .failed(
            PlatformWalletError.identityNotFound("raw", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)),
            handedOver: false)
        let executor = makeExecutor()
        let outcome = await confirmSend(executor, try await prepare(executor, .platformToIdentity))
        XCTAssertTrue(isNotSent(outcome, "identityNotFound"), "\(outcome)")
        XCTAssertTrue(logged.last.map { isNotSent($0, "identityNotFound") } ?? false)
    }

    /// Platform could not be asked for the identity (code 80), so nothing was signed, and Rust classes it not sent:
    /// Send failed with Retry, never the "Send in progress" Toast.
    func testPlatformToIdentityIdentityLookupFailureIsNotSent() async throws {
        identityTopUp.result = .failed(
            PlatformWalletError.identityLookupFailed("raw", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)),
            handedOver: false)
        let executor = makeExecutor()
        let outcome = await confirmSend(executor, try await prepare(executor, .platformToIdentity))
        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
    }

    func testPlatformToIdentityFailureAfterTheMoneyWasHandedOverIsInFlightEvenForAPreBroadcastError() async throws {
        identityTopUp.result = .failed(CoordinatorError.noWallet, handedOver: true)
        let executor = makeExecutor()
        let outcome = await confirmSend(executor, try await prepare(executor, .platformToIdentity))
        XCTAssertTrue(isInFlight(outcome), "the credits left the source: \(outcome)")
    }

    /// Shielded to an Identity ID is one top-up from the pool on the Shielded seam, with the entered identity and
    /// the amount, whoever owns the identity; the unshield-then-top-up seam is never used.
    func testShieldedToIdentityRunsTheOneStepTopUpOnceWithTheIdentityAndTheAmount() async throws {
        let executor = makeExecutor()
        let outcome = await confirmSend(executor, try await prepare(executor, .shieldedToIdentity))

        XCTAssertTrue(isSent(outcome), "\(outcome)")
        XCTAssertEqual(credits.runs.map(\.route), [.shieldedToIdentity])
        XCTAssertEqual(credits.runs.first?.destination, destination(for: .shieldedToIdentity))
        XCTAssertEqual(credits.runs.first?.amount, Self.amount)
        XCTAssertTrue(identityTopUp.runs.isEmpty, "never the unshield and topUpIdentityFromAddresses seam")
    }

    func testShieldedToIdentityUnconfirmedIsInFlightAndARefusalBeforeSubmissionIsNotSent() async throws {
        let executor = makeExecutor()
        credits.result = .unconfirmed
        let unconfirmed = await confirmSend(executor, try await prepare(executor, .shieldedToIdentity))
        credits.result = .failed(CoordinatorError.shieldedBalanceUnavailable, handedOver: false)
        let refused = await confirmSend(executor, try await prepare(executor, .shieldedToIdentity))

        XCTAssertTrue(isInFlight(unconfirmed), "\(unconfirmed)")
        XCTAssertTrue(isNotSent(refused, "failed"), "\(refused)")
        XCTAssertTrue(identityTopUp.runs.isEmpty)
    }

    func testCreditSourceDiscardSpendsNothingAndSendAfterwardsIsNotSentFailed() async throws {
        let executor = makeExecutor()
        for route in creditRoutes {
            let prepared = try await prepare(executor, route)
            let linesBefore = logged.count
            executor.discard(prepared)
            XCTAssertEqual(logged.count, linesBefore, "Cancel on Confirm is not an outcome: \(route)")

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isNotSent(outcome, "failed"), "\(route): \(outcome)")
            XCTAssertEqual(logged.count, linesBefore + 1, "one outcome line per send: \(route)")
        }
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
    }

    // MARK: - Max (isMax carried from prepare to the seams)

    func testPrepareCarriesIsMaxOnThePreparedSend() async throws {
        let executor = makeExecutor()
        for route in [SendRoute.coreToCore] + twoStepRoutes + creditRoutes {
            let plain = try await prepare(executor, route)
            let max = try await prepare(executor, route, isMax: true)

            XCTAssertFalse(plain.isMax, "\(route)")
            XCTAssertTrue(max.isMax, "\(route)")
        }
    }

    func testShieldedAndPlatformCoordinatorRoutesReceiveIsMaxOnSend() async throws {
        let executor = makeExecutor()
        for route in coordinatorRoutes {
            _ = await confirmSend(executor, try await prepare(executor, route, isMax: true))
            _ = await confirmSend(executor, try await prepare(executor, route))
        }

        // shieldedTo* live: sweepAll true; platformToCore withdraws the Max amount exactly.
        XCTAssertEqual(credits.runs.map(\.isMax), coordinatorRoutes.flatMap { _ in [true, false] })
    }

    /// A sweep plan of 6_082_800 + 800 credits is not whole duffs: Continue plans exactly those credits, and the
    /// Shielded seam gets the SDK plan made for them. A typed amount is planned for its credits; on a withdrawal to
    /// Core with the Core fee on top (`WithdrawalCoreFee.grossCredits`), so the recipient receives the typed amount.
    func testShieldedMaxHandsThePlansExactCreditsToTheSeam() async throws {
        let planCredits: UInt64 = 60_828_000 + 800
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes {
            _ = await confirmSend(executor, try await prepare(
                executor, route, amount: planCredits / 1000, isMax: true, sweepCredits: planCredits))
            _ = await confirmSend(executor, try await prepare(executor, route))
        }

        func typedCredits(_ route: SendRoute) -> UInt64 {
            route == .shieldedToCore ? Self.amount * 1000 + WithdrawalCoreFee.feeCredits : Self.amount * 1000
        }
        XCTAssertEqual(credits.runs.map(\.planCredits),
                       shieldedCoordinatorRoutes.flatMap { [planCredits, typedCredits($0)] })
        XCTAssertEqual(shieldedPlans.calls.map(\.amount),
                       shieldedCoordinatorRoutes.flatMap { [.sweepAll, .exact(typedCredits($0))] })
    }

    /// The biometric limit counts the plan's total debit, rounded up to duffs once: rounding the sweep down and the
    /// fee up separately loses a duff when the two remainders add up to more than one.
    func testShieldedMaxAsksForThePlansTotalDebitRoundedUpOnce() async throws {
        shieldedPlans.feeCredits = 500_000
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes {
            // A sweep above the Core fee a withdrawal's sweep carries (`WithdrawalCoreFee`), so the range admits it.
            let prepared = try await prepare(executor, route, amount: 60_828, isMax: true, sweepCredits: 60_828_800)
            await assertAuthorized(executor, prepared)
        }
        XCTAssertEqual(prompt.spendAmounts, shieldedCoordinatorRoutes.map { _ in 61_329 })
    }

    /// Continue plans every Shielded spend, Max and typed, for each route's own spend; Confirm shows the plan's fee as
    /// exact (in duffs rounded up), not the Send screen's estimate.
    func testShieldedSpendPreparesThePlansExactFeeOnEveryRoute() async throws {
        shieldedPlans.feeCredits = 7_000_001
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes {
            let max = try await prepare(executor, route, amount: 60_828, isMax: true, sweepCredits: 60_828_000)
            XCTAssertEqual(max.fee, 7_001, "\(route)")
            XCTAssertEqual(max.shieldedPlan?.amountCredits, 60_828_000, "\(route)")
            let typed = try await prepare(executor, route)
            // A typed withdrawal to Core: everything that leaves the pool beyond the typed amount, the pool fee and the
            // Core fee it carries, rounded up to duffs.
            let typedFeeCredits = 7_000_001 + (route == .shieldedToCore ? WithdrawalCoreFee.feeCredits : 0)
            XCTAssertEqual(typed.fee, (typedFeeCredits + 999) / 1000, "\(route)")
            XCTAssertEqual(typed.recipientAmount, Self.amount, "\(route)")
            XCTAssertEqual(route.feePrecision, .exact, "\(route)")
        }
        XCTAssertEqual(shieldedPlans.calls.map(\.route), shieldedCoordinatorRoutes.flatMap { [$0, $0] })
        XCTAssertTrue(fees.calls.isEmpty, "a Shielded spend is not estimated at Continue")
        XCTAssertEqual(LiveShieldedSpendPlanner.kind(of: .shieldedToCore), .withdrawal)
        XCTAssertEqual(LiveShieldedSpendPlanner.kind(of: .shieldedToShielded), .transfer)
        XCTAssertEqual(LiveShieldedSpendPlanner.kind(of: .shieldedToPlatform), .unshield)
        XCTAssertEqual(LiveShieldedSpendPlanner.kind(of: .shieldedToIdentity), .identityTopUp)
        XCTAssertNil(LiveShieldedSpendPlanner.kind(of: .platformToCore))
    }

    /// A typed withdrawal to Core is what the recipient receives (#1606): it is planned carrying the Core fee on top,
    /// the recipient amount is the typed amount (not a quote), and the fee is the pool fee plus the Core fee.
    func testShieldedWithdrawalKeepsThePoolFeeAndQuotesTheRecipientAmount() async throws {
        shieldedPlans.coreFeeCredits = WithdrawalCoreFee.feeCredits
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .shieldedToCore)
        XCTAssertEqual(shieldedPlans.calls.last?.amount, .exact(Self.amount * 1000 + WithdrawalCoreFee.feeCredits))
        XCTAssertEqual(prepared.amount, Self.amount)
        XCTAssertEqual(prepared.fee, Self.twoStepFee + WithdrawalCoreFee.feeDuffs, "the pool fee and the Core fee")
        XCTAssertEqual(prepared.recipientAmount, Self.amount)
    }

    /// A withdrawal to Core is planned for its destination (a P2SH address has a longer script than the P2PKH the SDK
    /// assumes without one), typed, a link amount and a Max alike; the plan is the one the spend runs. The other
    /// Shielded routes plan with no Core address. The seam's sweep re-plan reads the same destination
    /// (`LiveShieldedSpendPlanner.coreAddress`).
    func testAShieldedWithdrawalIsPlannedForItsDestination() async throws {
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes {
            let max = try await prepare(executor, route, amount: 60_828, isMax: true, sweepCredits: 60_828_000)
            let typed = try await prepare(executor, route)
            let expected = route == .shieldedToCore ? Self.coreAddress : nil
            XCTAssertEqual(shieldedPlans.coreAddresses.suffix(2), [expected, expected], "\(route)")
            XCTAssertEqual(LiveShieldedSpendPlanner.coreAddress(route: route, destination: destination(for: route)),
                           expected, "\(route)")
            _ = await confirmSend(executor, typed)
            XCTAssertEqual(credits.runs.last?.planCredits, typed.shieldedPlan?.amountCredits, "\(route): the plan runs")
            executor.discard(max)
        }
        _ = try await executor.prepare(
            route: .shieldedToCore, destination: linkDestination(), amount: Self.linkAmount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        XCTAssertEqual(shieldedPlans.coreAddresses.last, Self.coreAddress)
    }

    /// Every plan failure is not sent; the wallet does not allow running these again.
    private static let planRefused = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
    /// The code the wallet folds notes short (and its store and build failures) into.
    private static let fold = PlatformWalletError.walletOperation("notes", payment: planRefused)

    /// The SDK's refusals at Continue, read once (`ShieldedRefusal.read`) and before the PIN. A Max the SDK refuses
    /// goes back to Send, which plans it again and says why; a plan not made (retryable, raised in Swift without a
    /// class, or not the SDK's) blocks Confirm with Try again. A typed amount goes back to Send with its reason under
    /// it and Continue on (the fold code with no earlier spend confirming is the balance's own words); only a refusal
    /// an app update alone lifts keeps Continue off.
    func testShieldedPlanRefusalsAtContinue() async {
        func refused(_ refusal: ShieldedRefusal) -> ExternalSendError { .amountRefused(refusal) }
        let cases: [(String, Error, waiting: Bool, max: ExternalSendError, typed: ExternalSendError)] = [
            ("fold", Self.fold, false, .balanceNotEnough, .balanceNotEnough),
            ("fold waiting", Self.fold, true, .balanceNotEnough, refused(.earlierPaymentPending)),
            ("tip pending", PlatformWalletError.shieldedTipPending("tip", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.blockedByAnotherPayment)),
            ("78", PlatformWalletError.shieldedSpendTooManyNotes("78", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.tooManyNotes)),
            ("79", PlatformWalletError.shieldedWithdrawalAmountOutOfRange("79", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.outsideWithdrawalRange)),
            ("recovery", PlatformWalletError.shieldedRecoveryKeysRequired("keys", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.needsRecovery)),
            ("81", PlatformWalletError.networkProtocolVersionUnsupported("81", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.permanent)),
            ("FFI invalidParameter", PlatformWalletError.invalidParameter("2", payment: Self.planRefused), false,
             .balanceNotEnough, refused(.permanent)),
            ("Swift invalidParameter", PlatformWalletError.invalidParameter("walletId"), false,
             .feeUnavailable, .feeUnavailable),
            ("Swift invalidHandle", PlatformWalletError.invalidHandle("not configured"), false,
             .feeUnavailable, .feeUnavailable),
            ("19 retryable", PlatformWalletError.shieldedNoRecordedAnchor(
                "19", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)), false,
             .feeUnavailable, .feeUnavailable),
            ("not the SDK's", LiveShieldedSpendPlanner.PlanUnavailable(), false, .feeUnavailable, .feeUnavailable),
        ]
        let executor = makeExecutor()
        for (name, error, waiting, maxError, typedError) in cases {
            shieldedPlans.error = error
            for (isMax, expected) in [(true, maxError), (false, typedError)] {
                // A Max waiting for an earlier spend is refused before the SDK is asked.
                shieldedWaiting = waiting ? .waiting(5_000) : .clear
                let prompts = prompt.spendAmounts.count
                do {
                    _ = try await prepare(executor, .shieldedToCore, amount: 60_820, isMax: isMax)
                    XCTFail("\(name) isMax=\(isMax)")
                } catch {
                    XCTAssertEqual(error as? ExternalSendError, expected, "\(name) isMax=\(isMax)")
                }
                XCTAssertEqual(prompt.spendAmounts.count, prompts, "\(name) isMax=\(isMax): no PIN for a refusal")
            }
        }
        shieldedPlans.error = nil
        shieldedWaiting = .clear
    }

    /// A Shielded Max goes only while it is still the whole sweep, on every route: an earlier spend still confirming,
    /// or a fresh sweep plan of other credits (a note arrived or left), sends the holder back to Send, which plans
    /// the Max again and says why; the SDK is not asked while a spend confirms.
    func testAShieldedMaxThatIsNoLongerTheWholeSweepIsPlannedAgain() async {
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes {
            sweepMoved = true
            shieldedPlans.sweepCredits = 6_082_800 + 1_000
            await assertPrepareThrows(route, .balanceNotEnough, amount: 6_082, isMax: true)
            shieldedPlans.sweepCredits = 6_082_800
            shieldedWaiting = .waiting(5_000)
            let asked = shieldedPlans.calls.count
            // A contact is not paid at all while an earlier Shielded spend confirms.
            await assertPrepareThrows(
                route, route == .shieldedToContact ? .refused(.contact(.earlierPaymentConfirming)) : .balanceNotEnough,
                amount: 6_082, isMax: true)
            XCTAssertEqual(shieldedPlans.calls.count, asked, "\(route)")
            XCTAssertTrue(prompt.spendAmounts.isEmpty, "\(route): no PIN for a Max planned again")
            shieldedWaiting = .clear
            sweepMoved = false
        }
    }

    /// At execute, every Shielded route reads the spend's failure as the base does (#1642): a recovery code is
    /// another payment that may block it, and an unclassified handle or parameter refusal is not proven before the
    /// payment left, so both stay in progress; the planning steps read them apart (`ShieldedRefusal.read`).
    func testEveryShieldedRouteKeepsTheBaseReadingOfARecoveryOrAnUnclassedRefusalAtExecute() async throws {
        let executor = makeExecutor()
        let cases: [PlatformWalletError] = [
            .shieldedRecoveryCorrupted("record", payment: Self.planRefused),
            .shieldedRecoveryKeysRequired("keys", payment: Self.planRefused),
            .invalidHandle("manager shutdown is in progress"),
            .invalidParameter("walletId must be exactly 32 bytes"),
        ]
        for route in shieldedCoordinatorRoutes {
            for error in cases {
                credits.result = .failed(CoordinatorError.transferFailed(error), handedOver: false)
                let outcome = await confirmSend(executor, try await prepare(executor, route))
                XCTAssertTrue(isInFlight(outcome), "\(route) \(error): \(outcome)")
            }
        }
        credits.result = .completed
    }

    /// Each Shielded route's coordinator call carries the plan prepared at Continue and its credits, a Max as a sweep;
    /// without a plan nothing is called. A withdrawal is planned at the coordinator's Core fee rate, which the
    /// withdrawal runs at (the rate its plan carries); the other kinds have none.
    @MainActor
    func testEachShieldedRoutesCoordinatorCallCarriesThePlanAndItsCredits() throws {
        let plan = PlannedShieldedSpend(amountCredits: 6_082_800, recipientCredits: 6_082_800, feeCredits: 1,
                                        totalDebitedCredits: 6_082_801, digest: Data([7]))
        let identityText = "4EfA9Jrvv3nnCFdSf7fad59851iiTRZ6Wcu6YVJ4iSeF"
        let identityId = ScriptAddressCodec.base58Decode(identityText)
        let shielded = Destination(type: .shieldedAddress, text: "dash1-shielded-recipient")
        let shieldedText = try shieldedText(mainnet: WalletEnvironment.isMainnet)
        let raw43 = try XCTUnwrap(ShieldedDestination.raw43(shieldedText))
        let calls: [(SendRoute, Destination)] = [
            (.shieldedToShielded, Destination(type: .shieldedAddress, text: shieldedText)),
            (.shieldedToContact, Destination(type: .dashPayContact(Self.contact), text: shieldedText)),
            (.shieldedToCore, Destination(type: .coreAddress, text: Self.coreAddress)),
            (.shieldedToPlatform, Destination(type: .platformAddress, text: "dash1-platform-recipient")),
            (.shieldedToIdentity, Destination(type: .identityID, text: identityText)),
        ]
        for (route, destination) in calls {
            for isMax in [true, false] {
                let step = LiveShieldedPlatformSend.shieldedSpendStep(
                    route: route, destination: destination, credits: 6_082_800, isMax: isMax, plan: plan)
                guard case .call(let call) = step else { return XCTFail("\(route)") }
                switch call {
                case .withdraw(let credits, let sweepAll, let address, let carried):
                    XCTAssertEqual(route, .shieldedToCore)
                    XCTAssertEqual([credits, sweepAll ? 1 : 0], [6_082_800, isMax ? 1 : 0])
                    XCTAssertEqual(address, Self.coreAddress)
                    XCTAssertEqual(carried, plan)
                case .unshield(let credits, let sweepAll, let address, let carried):
                    XCTAssertEqual(route, .shieldedToPlatform)
                    XCTAssertEqual([credits, sweepAll ? 1 : 0], [6_082_800, isMax ? 1 : 0])
                    XCTAssertEqual(address, "dash1-platform-recipient")
                    XCTAssertEqual(carried, plan)
                case .identityTopUp(let credits, let sweepAll, let id, let carried):
                    XCTAssertEqual(route, .shieldedToIdentity)
                    XCTAssertEqual([credits, sweepAll ? 1 : 0], [6_082_800, isMax ? 1 : 0])
                    XCTAssertEqual(id, identityId)
                    XCTAssertEqual(carried, plan)
                case .transfer(let credits, let sweepAll, let recipient, let carried):
                    XCTAssertTrue(route == .shieldedToShielded || route == .shieldedToContact, "\(route)")
                    XCTAssertEqual([credits, sweepAll ? 1 : 0], [6_082_800, isMax ? 1 : 0])
                    XCTAssertEqual(recipient, raw43)
                    XCTAssertEqual(carried, plan)
                }
            }
            guard case .refused(.notStarted) = LiveShieldedPlatformSend.shieldedSpendStep(
                route: route, destination: destination, credits: 1, isMax: false, plan: nil) else {
                return XCTFail("\(route) without a plan")
            }
        }
        // Shielded to Shielded needs a recipient it can read before its plan.
        guard case .refused(.failed) = LiveShieldedPlatformSend.shieldedSpendStep(
            route: .shieldedToShielded, destination: shielded, credits: 1, isMax: false, plan: plan) else {
            return XCTFail("an unreadable Shielded recipient")
        }
        XCTAssertEqual(LiveShieldedSpendPlanner.coreFeePerByte(.withdrawal),
                       ShieldedTransferCoordinator.withdrawalCoreFeePerByte)
        for kind in [ShieldedSpendKind.transfer, .unshield, .identityTopUp] {
            XCTAssertNil(LiveShieldedSpendPlanner.coreFeePerByte(kind), "\(kind)")
        }
    }

    /// Earlier spends the app cannot read: a Max is not sent without knowing it is still the whole sweep (Try again,
    /// without asking the SDK), and the fold code on a typed amount cannot be read as notes short (Try again).
    func testUnreadableEarlierSpendsAtContinueAreTryAgain() async {
        shieldedWaiting = .unknown
        let asked = shieldedPlans.calls.count
        // A Max to Core above the Core fee the sweep carries (`WithdrawalCoreFee`), so the range admits it.
        await assertPrepareThrows(.shieldedToCore, .feeUnavailable, amount: 60_820, isMax: true)
        XCTAssertEqual(shieldedPlans.calls.count, asked)
        shieldedPlans.error = Self.fold
        await assertPrepareThrows(.shieldedToCore, .feeUnavailable, amount: 6_082)
        shieldedPlans.error = nil
        shieldedWaiting = .clear
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    private static let linkAmount: UInt64 = 1_000_000

    private func linkDestination(_ amount: UInt64 = linkAmount) -> Destination {
        Destination(type: .coreAddress, text: Self.coreAddress, amountDuffs: amount)
    }

    /// A Core link's own amount, paid from Shielded, reaches the recipient: like a typed amount it is what the Core
    /// recipient receives (#1606), so it is planned once carrying the Core fee on top
    /// (`WithdrawalCoreFee.grossCredits`), and that plan's quote reaches the link amount. Confirm shows the link amount
    /// as what the recipient gets (not a quote) and the pool fee plus the Core fee as the fee; the spend runs that plan.
    func testACoreLinkAmountFromShieldedIsGrossedUpToReachTheRecipient() async throws {
        let link = Self.linkAmount * 1000
        let gross = link + WithdrawalCoreFee.feeCredits
        XCTAssertEqual(WithdrawalCoreFee.grossCredits(forRecipientCredits: link), gross)
        shieldedPlans.coreFeeCredits = WithdrawalCoreFee.feeCredits
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToCore, destination: linkDestination(), amount: Self.linkAmount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        XCTAssertEqual(shieldedPlans.calls.map(\.amount), [.exact(gross)])
        XCTAssertEqual(prepared.amount, Self.linkAmount)
        XCTAssertEqual(prepared.recipientAmount, Self.linkAmount)
        XCTAssertEqual(prepared.fee, Self.twoStepFee + WithdrawalCoreFee.feeDuffs, "the pool fee and the Core fee")
        XCTAssertEqual(prepared.shieldedPlan?.amountCredits, gross)
        _ = await confirmSend(executor, prepared)
        XCTAssertEqual(credits.runs.last?.planCredits, gross)
    }

    /// When the plan's quote leaves the recipient short of the amount (the protocol took more than the Core fee),
    /// Shielded does not pay it: back to Send with its reason, Continue off, no PIN; a link amount and a typed amount
    /// alike. An edited amount the quote reaches is planned once and prepared for exactly that amount.
    func testACoreLinkAmountShielededCannotReachIsRefusedAndAnEditedAmountIsTyped() async throws {
        let link = Self.linkAmount * 1000
        let gross = WithdrawalCoreFee.grossCredits(forRecipientCredits: link)
        shieldedPlans.recipientOf = { $0 == gross ? link - 1 : WithdrawalCoreFee.recipientCredits(fromGrossCredits: $0) }
        let executor = makeExecutor()
        for destination in [linkDestination(), Destination(type: .coreAddress, text: Self.coreAddress)] {
            let asked = shieldedPlans.calls.count
            do {
                _ = try await executor.prepare(
                    route: .shieldedToCore, destination: destination, amount: Self.linkAmount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                XCTFail("a short withdrawal was prepared: \(destination)")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, .amountRefused(.recipientShortOfLink), "\(destination)")
            }
            XCTAssertEqual(shieldedPlans.calls.count, asked + 1, "planned once: \(destination)")
        }
        XCTAssertTrue(ShieldedRefusal.recipientShortOfLink.blocksContinue)
        XCTAssertTrue(prompt.spendAmounts.isEmpty)

        let asked = shieldedPlans.calls.count
        let edited = try await executor.prepare(
            route: .shieldedToCore, destination: linkDestination(), amount: Self.linkAmount + 1,
            isMax: false, sweepCredits: nil, destinationOwner: .unknownToSite)
        XCTAssertEqual(shieldedPlans.calls.count, asked + 1, "an edited amount is planned once")
        XCTAssertEqual(shieldedPlans.calls.last?.amount,
                       .exact(WithdrawalCoreFee.grossCredits(forRecipientCredits: (Self.linkAmount + 1) * 1000)))
        XCTAssertEqual(edited.recipientAmount, Self.linkAmount + 1)
        shieldedPlans.recipientOf = nil
    }

    /// A link amount is planned once, carrying the Core fee on top; a quote that reaches the amount, or exceeds it,
    /// prepares exactly the link amount for the recipient.
    func testALinkAmountTheFirstPlanDeliversIsPlannedOnce() async throws {
        let gross = WithdrawalCoreFee.grossCredits(forRecipientCredits: Self.linkAmount * 1000)
        for coreFee in [WithdrawalCoreFee.feeCredits, 0] {
            shieldedPlans.coreFeeCredits = coreFee
            let asked = shieldedPlans.calls.count
            let prepared = try await makeExecutor().prepare(
                route: .shieldedToCore, destination: linkDestination(), amount: Self.linkAmount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            XCTAssertEqual(shieldedPlans.calls.dropFirst(asked).map(\.amount), [.exact(gross)], "core fee \(coreFee)")
            XCTAssertEqual(prepared.recipientAmount, Self.linkAmount, "core fee \(coreFee)")
        }
    }

    /// No outcome on a link is the link's own: its one plan is the typed amount's plan, so every refusal of it, and a
    /// quote short of the amount, reads as for a typed amount; no sweep is asked.
    func testEveryRefusalOnALinkReadsAsForATypedAmount() async {
        let link = Self.linkAmount * 1000
        shieldedPlans.coreFeeCredits = WithdrawalCoreFee.feeCredits
        shieldedPlans.sweepCredits = 5_000_000_000
        let outOfRange = PlatformWalletError.shieldedWithdrawalAmountOutOfRange("79", payment: Self.planRefused)
        let tooMany = PlatformWalletError.shieldedSpendTooManyNotes("78", payment: Self.planRefused)
        let pending = PlatformWalletError.shieldedTipPending("tip", payment: Self.planRefused)
        let unsupported = PlatformWalletError.networkProtocolVersionUnsupported("81", payment: Self.planRefused)
        let gross = ShieldedSpendAmount.exact(WithdrawalCoreFee.grossCredits(forRecipientCredits: link))
        let cases: [(String, (ShieldedSpendAmount) -> Error?, ExternalSendError)] = [
            ("79", { $0 == gross ? outOfRange : nil }, .amountRefused(.outsideWithdrawalRange)),
            ("notes short", { $0 == gross ? Self.fold : nil }, .balanceNotEnough),
            ("78", { $0 == gross ? tooMany : nil }, .amountRefused(.tooManyNotes)),
            ("pending", { $0 == gross ? pending : nil }, .amountRefused(.blockedByAnotherPayment)),
            ("81", { $0 == gross ? unsupported : nil }, .amountRefused(.permanent)),
        ]
        let destinations = [linkDestination(), Destination(type: .coreAddress, text: Self.coreAddress)]
        let executor = makeExecutor()
        for (name, errorFor, expected) in cases {
            shieldedPlans.errorFor = errorFor
            for destination in destinations {
                do {
                    _ = try await executor.prepare(
                        route: .shieldedToCore, destination: destination, amount: Self.linkAmount, isMax: false,
                        sweepCredits: nil, destinationOwner: .unknownToSite)
                    XCTFail("\(name): \(destination)")
                } catch {
                    XCTAssertEqual(error as? ExternalSendError, expected, "\(name): \(destination)")
                }
            }
        }
        shieldedPlans.errorFor = nil
        shieldedPlans.recipientOf = { _ in link - 1 }
        for destination in destinations {
            do {
                _ = try await executor.prepare(
                    route: .shieldedToCore, destination: destination, amount: Self.linkAmount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                XCTFail("short quote: \(destination)")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, .amountRefused(.recipientShortOfLink), "\(destination)")
            }
        }
        shieldedPlans.recipientOf = nil
        XCTAssertFalse(shieldedPlans.calls.contains { $0.amount == .sweepAll }, "no sweep on a link")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertFalse(ShieldedRefusal.outsideWithdrawalRange.blocksContinue)
        XCTAssertFalse(ShieldedRefusal.tooManyNotes.blocksContinue)
        XCTAssertTrue(ShieldedRefusal.permanent.blocksContinue)
        XCTAssertTrue(ShieldedRefusal.recipientShortOfLinkText.hasSuffix("."))
    }

    /// A Core to Core preparation its Confirm left asks for no PIN and sends nothing: preparing never prompts
    /// (Confirm's Send does), and Confirm discards a send prepared after it closed.
    func testALeftCoreToCorePreparationAsksForNoPIN() async {
        let executor = makeExecutor()
        let task = Task { try await prepare(executor, .coreToCore) }
        task.cancel()
        _ = try? await task.value
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertEqual(standard.broadcasts, 0)
    }

    /// Send's funding check reads an earlier Shielded spend still confirming as that, before any Continue: the
    /// earlier-payment reason, not the fee failure; records it cannot read leave the ceiling unread (Try again).
    func testTheShieldedFundingLimitReadsEarlierSpendsFirst() async {
        platformFunding.spendWaiting = .waiting(5_000)
        let waiting = await platformFunding.fundingLimit(route: .shieldedToShielded)
        XCTAssertEqual(waiting, .earlierSpendWaiting)
        XCTAssertEqual(FakePlatformSendFunding.check(amountDuffs: 1, against: waiting), .earlierPaymentPending)
        platformFunding.spendWaiting = .unknown
        let unknown = await platformFunding.fundingLimit(route: .shieldedToShielded)
        XCTAssertEqual(unknown, .unread)
        platformFunding.spendWaiting = .clear
        let clear = await platformFunding.fundingLimit(route: .shieldedToShielded)
        XCTAssertEqual(clear, .shieldedCeiling(.max))
    }

    /// A preparation its Confirm left while the plan ran (closed, or another source picked) asks for no PIN.
    func testAPreparationCancelledWhilePlanningAsksForNoPIN() async {
        var release: CheckedContinuation<Void, Never>?
        shieldedPlans.suspension = { await withCheckedContinuation { release = $0 } }
        let executor = makeExecutor()
        let task = Task { try await prepare(executor, .shieldedToShielded) }
        while release == nil { await Task.yield() }
        task.cancel()
        release?.resume()
        shieldedPlans.suspension = nil
        _ = try? await task.value
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// Duffs round the plan's credits (the fee up, a Max's sweep down): such a prepared send says so, and Confirm
    /// shows it as an estimate; whole-duff credits stay exact.
    func testAShieldedPlanRoundedToDuffsIsMarked() async throws {
        let executor = makeExecutor()
        let whole = try await prepare(executor, .shieldedToPlatform)
        XCTAssertFalse(whole.isRounded)
        shieldedPlans.feeCredits = 120_222_800
        let roundedFee = try await prepare(executor, .shieldedToPlatform)
        XCTAssertTrue(roundedFee.isRounded)
        shieldedPlans.feeCredits = Self.twoStepFee * 1000
        let roundedSweep = try await prepare(executor, .shieldedToPlatform, amount: 6_082, isMax: true,
                                             sweepCredits: 6_082_800)
        XCTAssertTrue(roundedSweep.isRounded)
    }

    /// The one reading of the SDK's Shielded refusals. Every plan failure is not sent; the fold code is notes short,
    /// or an earlier payment while this wallet's earlier spend confirms; a blocking code of its own is an earlier
    /// payment, the recovery codes aside (recovery needed); 78, 79 and 77 are their own; 81 and a refused parameter
    /// are permanent only as the FFI classes them; anything else (retryable, raised in Swift, not the SDK's) is Try
    /// again.
    func testShieldedRefusalReadsEveryPlanFailureOnce() {
        let again = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        let cases: [(Error, ShieldedSpendWaiting, ShieldedRefusal)] = [
            (Self.fold, .clear, .notesShort),
            (Self.fold, .waiting(5_000), .earlierPaymentPending),
            // Records that cannot be read cannot tell notes short from an earlier spend: Try again.
            (Self.fold, .unknown, .unreadable),
            (PlatformWalletError.unknown("?", payment: Self.planRefused), .clear, .notesShort),
            (PlatformWalletError.shieldedIdentityDebitPending("debit", payment: Self.planRefused), .clear,
             .blockedByAnotherPayment),
            // Notes an unsettled Shielded payment holds: the app's own record of it clears the refusal, where it has one.
            (PlatformWalletError.shieldedBalanceHeld("130", payment: Self.planRefused), .waiting(5_000),
             .earlierPaymentPending),
            (PlatformWalletError.shieldedBalanceHeld("130", payment: Self.planRefused), .clear, .blockedByAnotherPayment),
            (PlatformWalletError.shieldedBalanceHeld("130", payment: Self.planRefused), .unknown, .blockedByAnotherPayment),
            (PlatformWalletError.unfinishedAssetLocks(outPoints: ["aa:0"], payment: Self.planRefused), .waiting(5_000),
             .blockedByAnotherPayment),
            (PlatformWalletError.publicContactRequestAlreadyDelivered("131", payment: Self.planRefused), .clear, .unreadable),
            (PlatformWalletError.shieldedRecoveryCorrupted("record", payment: Self.planRefused), .waiting(5_000), .needsRecovery),
            (PlatformWalletError.shieldedRecoveryKeysRequired("keys", payment: Self.planRefused), .clear, .needsRecovery),
            (PlatformWalletError.shieldedSpendTooManyNotes("78", payment: Self.planRefused), .waiting(5_000), .tooManyNotes),
            (PlatformWalletError.shieldedWithdrawalAmountOutOfRange("79", payment: Self.planRefused), .clear,
             .outsideWithdrawalRange),
            (PlatformWalletError.shieldedPlanChanged("77", payment: Self.planRefused), .clear, .planChanged),
            (PlatformWalletError.networkProtocolVersionUnsupported("81", payment: Self.planRefused), .clear, .permanent),
            (PlatformWalletError.invalidParameter("2", payment: Self.planRefused), .clear, .permanent),
            (PlatformWalletError.invalidParameter("walletId"), .clear, .unreadable),
            (PlatformWalletError.invalidHandle("shut down"), .clear, .unreadable),
            (PlatformWalletError.shieldedBroadcastFailed("16", payment: Self.planRefused), .clear, .unreadable),
            (PlatformWalletError.walletOperation("again", payment: again), .waiting(5_000), .unreadable),
            (PlatformWalletError.shieldedMerkleWitnessUnavailable("88", payment: again), .clear, .unreadable),
            (CoordinatorError.noManager, .clear, .unreadable),
        ]
        for (error, waiting, expected) in cases {
            XCTAssertEqual(ShieldedRefusal.read(error, earlierSpendWaiting: waiting), expected,
                           "\(SendDecision.errorName(error)) waiting=\(waiting)")
        }
    }

    /// A Max at spend goes only while it is still the whole sweep. An earlier spend confirming (before the re-plan, or
    /// read again after it failed) waits, as an earlier payment pending, without asking the SDK first. A fresh sweep
    /// selecting other notes (a small note arrived during Confirm), or one the SDK refuses as notes that changed (short,
    /// too many, out of range, changed), is a Max not confirmed: Send failed, the Max planned again. Any other refusal
    /// of that plan is not sent, as only a plan ran: a recovery to finish, an update needed, or a failure with Retry
    /// (retryable, raised in Swift, not the SDK's). The same selection goes.
    func testAShieldedMaxAtSpendIsReplannedAndComparedByDigest() async throws {
        var asked = 0
        let same = Data([1, 2, 3])
        func atSpend(waiting: ShieldedSpendWaiting = .clear, _ replan: () async throws -> Data) async -> Error? {
            await ShieldedTransferCoordinator.sweepRefusalAtSpend(
                plannedDigest: same, isSpendWaiting: { waiting }, replan: replan)
        }
        func coordinatorError(_ error: Error?) -> CoordinatorError? { error as? CoordinatorError }
        let waiting = await atSpend(waiting: .waiting(5_000)) { asked += 1; return same }
        XCTAssertEqual(asked, 0)
        // Earlier spends that cannot be read: not sent, Retry, without asking the SDK.
        let unknown = await atSpend(waiting: .unknown) { asked += 1; return same }
        XCTAssertEqual(asked, 0)
        XCTAssertTrue(isNotSent(SendOutcome(error: try XCTUnwrap(unknown)), "failed"))
        guard case .shieldedSweepWaiting(nil)? = coordinatorError(waiting) else { return XCTFail("\(String(describing: waiting))") }
        let unchanged = await atSpend { same }
        XCTAssertNil(unchanged)
        let moved = await atSpend { Data([9]) }
        guard case .shieldedSweepChanged? = coordinatorError(moved) else { return XCTFail("\(String(describing: moved))") }
        let short = await atSpend { throw Self.fold }
        guard case .shieldedSweepChanged? = coordinatorError(short) else { return XCTFail("\(String(describing: short))") }
        let blocked = await atSpend { throw PlatformWalletError.shieldedTipPending("tip", payment: Self.planRefused) }
        guard case .shieldedSweepWaiting(nil)? = coordinatorError(blocked) else { return XCTFail("\(String(describing: blocked))") }
        // Only a plan ran, so any other refusal of it is not sent: a recovery to finish with its own words; a retryable
        // code, a refusal raised in Swift (shutdown) or not the SDK's, and one only an update lifts, with Retry.
        let recovery = await atSpend {
            throw PlatformWalletError.shieldedRecoveryKeysRequired("keys", payment: Self.planRefused)
        }
        XCTAssertTrue(isNotSent(SendOutcome(error: try XCTUnwrap(recovery)), "needsRecovery"))
        let failures: [Error] = [
            PlatformWalletError.shieldedNoRecordedAnchor(
                "19", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)),
            PlatformWalletError.invalidHandle("manager shutdown is in progress"),
            PlatformWalletError.invalidParameter("walletId must be exactly 32 bytes"),
            LiveShieldedSpendPlanner.PlanUnavailable(),
        ]
        for failure in failures {
            let refused = await atSpend { throw failure }
            XCTAssertTrue(isNotSent(SendOutcome(error: try XCTUnwrap(refused)), "failed"), SendDecision.errorName(failure))
        }
        // One only an update lifts says so, once.
        let permanent = await atSpend {
            throw PlatformWalletError.networkProtocolVersionUnsupported("81", payment: Self.planRefused)
        }
        XCTAssertTrue(isNotSent(SendOutcome(error: try XCTUnwrap(permanent)), "shieldedNeedsUpdate"))
        // The fold code while an earlier spend still confirms (read after the re-plan failed) waits.
        final class Reads { var count = 0 }
        let reads = Reads()
        let laterWaiting = await ShieldedTransferCoordinator.sweepRefusalAtSpend(
            plannedDigest: same, isSpendWaiting: { reads.count += 1; return reads.count > 1 ? .waiting(1) : .clear }) {
                throw Self.fold
            }
        XCTAssertEqual(reads.count, 2)
        guard case .shieldedSweepWaiting(nil)? = coordinatorError(laterWaiting) else {
            return XCTFail("\(String(describing: laterWaiting))")
        }

        // Read as the executor reads a Shielded Max's failure: not confirmed (planned again), or an earlier payment.
        for route in shieldedCoordinatorRoutes {
            let changed = LiveShieldedPlatformSend.maxRead(CoordinatorError.shieldedSweepChanged, route: route, isMax: true)
            XCTAssertTrue(isNotSent(SendOutcome(error: changed), "balanceChanged"), "\(route)")
            let pending = LiveShieldedPlatformSend.maxRead(
                CoordinatorError.shieldedSweepWaiting(5_000), route: route, isMax: true)
            XCTAssertTrue(isNotSent(SendOutcome(error: pending), "earlierPaymentPending"), "\(route)")
            let unread = LiveShieldedPlatformSend.maxRead(
                ShieldedSpendPlanRefused(reason: .failed), route: route, isMax: true)
            XCTAssertTrue(isNotSent(SendOutcome(error: unread), "balanceChanged"), "\(route)")
            for reason in [NotSentReason.needsRecovery, .shieldedNeedsUpdate] {
                let refused = LiveShieldedPlatformSend.maxRead(
                    ShieldedSpendPlanRefused(reason: reason), route: route, isMax: true)
                XCTAssertTrue(isNotSent(SendOutcome(error: refused), reason.category), "\(route) \(reason)")
            }
        }
    }

    /// A Shielded to Core Max whose recipient would receive more than Platform's maximum withdrawal less the Core fee
    /// is not prepared: Send plans Max again, and the planner says why. The range is in what the recipient receives,
    /// the SDK plan's quote. The other Shielded routes have no such maximum.
    func testShieldedToCoreMaxAboveTheMaximumWithdrawalSendsBackToPlanMaxAgain() async throws {
        XCTAssertEqual(ExternalSendExecutor.withdrawalCredits(route: .identityToCore, amount: 7), 7)
        XCTAssertEqual(ExternalSendExecutor.withdrawalCredits(route: .shieldedToCore, amount: 7), 7_000)

        let above = IdentityWithdrawViewModel.maximumWithdrawalCredits + 1_000
        let executor = makeExecutor()
        do {
            _ = try await prepare(executor, .shieldedToCore, amount: above / 1000, isMax: true, sweepCredits: above)
            XCTFail("a withdrawal above the maximum was prepared")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }
        let transfer = try await prepare(executor, .shieldedToShielded, amount: above / 1000, isMax: true,
                                         sweepCredits: above)
        XCTAssertEqual(transfer.shieldedPlan?.amountCredits, above)
    }

    /// A Shielded to Core Max is checked against the withdrawal range on the recipient amount its SDK plan quotes for
    /// the destination, the one the Max planner checked, never on the sweep less the app's fixed Core fee: a
    /// destination whose Core fee is lower keeps its Max at the minimum, and one whose quote is below it does not.
    func testShieldedToCoreMaxIsCheckedOnThePlansRecipientAmount() async throws {
        let minimum = IdentityWithdrawViewModel.minimumWithdrawalCredits
        let lowerFee = WithdrawalCoreFee.feeCredits / 2
        let sweep = minimum + lowerFee
        XCTAssertLessThan(WithdrawalCoreFee.recipientCredits(fromGrossCredits: sweep), minimum,
                          "the fixed fee would read this sweep below the minimum")
        shieldedPlans.recipientOf = { $0 - lowerFee }
        let prepared = try await prepare(makeExecutor(), .shieldedToCore, amount: minimum / 1000, isMax: true,
                                         sweepCredits: sweep)
        XCTAssertEqual(prepared.recipientAmount, minimum / 1000)
        XCTAssertEqual(prepared.shieldedPlan?.amountCredits, sweep)

        shieldedPlans.recipientOf = { $0 - lowerFee - 1_000 }
        do {
            _ = try await prepare(makeExecutor(), .shieldedToCore, amount: minimum / 1000 - 1, isMax: true,
                                  sweepCredits: sweep)
            XCTFail("a Max whose recipient would receive less than the minimum was prepared")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }
    }

    /// Identity to Core never asks for more than Platform's maximum withdrawal, inclusive, on every path: its range is
    /// the Shielded one, an Identity Max fills the maximum (not a sweep), Send's funding step refuses a typed amount
    /// above it in the limit's words and preparation with `.balanceNotEnough`, and the dispatch guard refuses outside
    /// the range first and lets its bounds through. Identity to Platform and to an Identity are not withdrawals.
    func testIdentityToCoreNeverAsksForMoreThanTheMaximumWithdrawal() async throws {
        let maximum = IdentityWithdrawViewModel.maximumWithdrawalCredits
        XCTAssertEqual(ExternalSendExecutor.withdrawalCreditsRange(.identityToCore),
                       IdentityWithdrawViewModel.minimumWithdrawalCredits ... maximum)
        XCTAssertNil(ExternalSendExecutor.withdrawalCreditsRange(.identityToPlatform))
        XCTAssertEqual(ExternalSendExecutor.identityMaxCredits(2 * maximum, route: .identityToCore), maximum)
        XCTAssertEqual(ExternalSendExecutor.identityMaxCredits(maximum - 1, route: .identityToCore), maximum - 1)
        XCTAssertEqual(ExternalSendExecutor.identityMaxCredits(2 * maximum, route: .identityToIdentity), 2 * maximum)
        let live = LivePlatformSendFunding()
        let recipient = destination(for: .identityToCore)
        let above = await live.fundingCheck(
            route: .identityToCore, destination: recipient, amountDuffs: maximum / 1000 + 1, isMax: false)
        XCTAssertEqual(above, .aboveShieldedCeiling(maximum))
        let atMax = await live.fundingCheck(
            route: .identityToCore, destination: recipient, amountDuffs: maximum / 1000, isMax: true)
        XCTAssertEqual(atMax, .notChecked)
        XCTAssertEqual(SendViewModel.shieldedSpendLimitMessage(maximum, feeKind: nil),
                       IdentityWithdrawViewModel.maximumWithdrawalMessage)

        balances.spendable = 3 * maximum
        await assertPrepareThrows(.identityToCore, .balanceNotEnough, amount: maximum + 1000)
        let prepared = try await prepare(makeExecutor(), .identityToCore, amount: maximum, isMax: true)
        XCTAssertEqual(prepared.amount, maximum)
        _ = try await prepare(makeExecutor(), .identityToCore, amount: maximum)
        _ = try await prepare(makeExecutor(), .identityToPlatform, amount: maximum + 1000)
        _ = try await prepare(makeExecutor(), .identityToIdentity, amount: maximum + 1000)

        let send = LiveIdentityCreditsSend()
        for amount in [maximum + 1, IdentityWithdrawViewModel.minimumWithdrawalCredits - 1] {
            let result = await send.run(
                route: .identityToCore, destination: destination(for: .identityToCore), identityId: Self.identityA,
                amountCredits: amount, bindingFeeCredits: 0, isMax: false, destinationOwner: .unknownToSite)
            guard case .failed(let refusal, handedOver: false) = result else { return XCTFail("\(amount): \(result)") }
            XCTAssertEqual(refusal is MinimumAmountRefusal, amount < maximum, "\(amount)")
            XCTAssertEqual(refusal.localizedDescription == IdentityWithdrawViewModel.maximumWithdrawalMessage,
                           amount > maximum, "\(amount)")
        }
        // The bounds and a transfer to an Identity pass the guard: with no wallet in tests the seam then starts nothing.
        let passing: [(SendRoute, UInt64)] = [
            (.identityToCore, maximum), (.identityToCore, IdentityWithdrawViewModel.minimumWithdrawalCredits),
            (.identityToIdentity, maximum + 1),
        ]
        for (route, amount) in passing {
            let result = await send.run(
                route: route, destination: destination(for: route), identityId: Self.identityA,
                amountCredits: amount, bindingFeeCredits: 0, isMax: false, destinationOwner: .unknownToSite)
            guard case .notStarted = result else { return XCTFail("\(route) \(amount): \(result)") }
        }
    }

    /// Platform's minimum output on an own Platform address comes from the one route-minimum table on the Internal
    /// Transfer too: an Identity → Platform or Core → Platform amount below it is refused with the Send minimum text,
    /// Continue stays off, and the transfer's own check before the PIN (the Identity screen's `withdraw`, the
    /// coordinator's Core → Platform funding) refuses it; a minimum that cannot be read keeps Core → Platform closed.
    func testTheInternalTransferToAPlatformAddressKeepsPlatformsMinimumOutput() async {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        let minimumText = SendAmountViewModel.minimumAmountText(500)
        XCTAssertEqual(ExternalSendExecutor.RouteMinimum.credits(7).floorCredits, 7)
        XCTAssertEqual(ExternalSendExecutor.RouteMinimum.none.floorCredits, 0)
        XCTAssertNil(ExternalSendExecutor.RouteMinimum.unreadable.floorCredits)

        let identityBelow = InternalTransferViewModel.makeForPreview(
            target: .platform, identitySource: true, amountText: "0.000004")
        XCTAssertEqual(identityBelow.resolvedWithdrawalTarget, .platform)
        XCTAssertEqual(identityBelow.platformOutputMinimumCredits, 500_000)
        XCTAssertFalse(identityBelow.canContinue)
        XCTAssertEqual(identityBelow.amountValidationMessage, minimumText)
        let identityAtMinimum = InternalTransferViewModel.makeForPreview(
            target: .platform, identitySource: true, amountText: "0.000005")
        XCTAssertTrue(identityAtMinimum.canContinue)
        XCTAssertNil(identityAtMinimum.amountValidationMessage)
        let identityToCore = InternalTransferViewModel.makeForPreview(
            target: .core, identitySource: true, amountText: "0.01")
        XCTAssertEqual(identityToCore.platformOutputMinimumCredits, 0, "a withdrawal to Core has its own range")

        let coreBelow = InternalTransferViewModel.makeForPreview(source: .core, target: .platform, amountText: "0.000004")
        XCTAssertFalse(coreBelow.canContinue)
        XCTAssertEqual(coreBelow.amountValidationMessage, minimumText)
        let coreAtMinimum = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform, amountText: "0.000005")
        XCTAssertNotEqual(coreAtMinimum.amountValidationMessage, minimumText)

        let screen = IdentityWithdrawViewModel()
        let sent = await screen.withdraw(identityId: Self.identityA, amountCredits: 499_999, target: .platform)
        XCTAssertFalse(sent)
        XCTAssertEqual(screen.errorMessage, NotSentReason.belowMinimum.localizedMessage)
        XCTAssertTrue(screen.failureSentNothing)

        let coordinator = ShieldedTransferCoordinator()
        await coordinator.performFundPlatform(recipientAmountDuffs: 499, lockValueDuffs: 1_000_000, maxFeeDuffs: 30_000)
        XCTAssertEqual((coordinator.lastFailure as? MinimumAmountRefusal)?.minimumCredits, 500_000)

        ExternalSendFeeEstimator.minOutputCredits = { nil }
        let unreadable = InternalTransferViewModel.makeForPreview(source: .core, target: .platform, amountText: "0.01")
        XCTAssertNil(unreadable.platformOutputMinimumCredits)
        XCTAssertFalse(unreadable.canContinue)
        XCTAssertNotNil(unreadable.amountValidationMessage)
        let unreadableAtSend = ShieldedTransferCoordinator()
        await unreadableAtSend.performFundPlatform(
            recipientAmountDuffs: 1_000_000, lockValueDuffs: 2_000_000, maxFeeDuffs: 30_000)
        guard case .addressFundingFeeUnavailable? = unreadableAtSend.lastFailure
            as? ShieldedTransferCoordinator.CoordinatorError else {
            return XCTFail("expected addressFundingFeeUnavailable, got \(String(describing: unreadableAtSend.lastFailure))")
        }
    }

    /// The old Identity screen checks the withdrawal range before the wallet and the PIN: a transparent withdrawal
    /// below the minimum or above the maximum is refused with the Send dispatch's texts; a Platform target is not.
    func testTheOldIdentityScreenRefusesAWithdrawalOutsideTheRangeBeforeTheWallet() async {
        let screen = IdentityWithdrawViewModel()
        let maximum = IdentityWithdrawViewModel.maximumWithdrawalCredits
        let refusals: [(UInt64, String)] = [
            (IdentityWithdrawViewModel.minimumWithdrawalCredits - 1, NotSentReason.belowMinimum.localizedMessage),
            (maximum + 1, IdentityWithdrawViewModel.maximumWithdrawalMessage),
        ]
        for (amount, text) in refusals {
            let sent = await screen.withdraw(identityId: Self.identityA, amountCredits: amount, target: .transparent)
            XCTAssertFalse(sent, "\(amount)")
            XCTAssertEqual(screen.errorMessage, text, "\(amount)")
            XCTAssertFalse(screen.isProcessing, "refused before the PIN")
        }
        // With no wallet in tests a Platform target stops at the wallet read instead.
        _ = await screen.withdraw(identityId: Self.identityA, amountCredits: maximum + 1, target: .platform)
        XCTAssertNotNil(screen.errorMessage)
        XCTAssertNotEqual(screen.errorMessage, IdentityWithdrawViewModel.maximumWithdrawalMessage)
    }

    /// A typed Shielded to Core amount is measured against a ceiling never above Platform's maximum withdrawal, also
    /// while the notes cannot price one, on Send and at preparation (the one funding step); the coordinator refuses
    /// above it at send with the limit's own words. The other fee kinds have no maximum.
    func testShieldedToCoreNeverAsksForMoreThanTheMaximumWithdrawal() async {
        let maximum = IdentityWithdrawViewModel.maximumWithdrawalCredits
        // The ceiling a sweep plan gives is capped at the maximum on a withdrawal only; a pool whose notes cannot pay
        // their fee is a ceiling of 0 (no typed amount, with the fee-above-balance words); notes that cannot establish
        // one give none, and a typed amount is then unknown (no wallet in tests).
        func plan(_ credits: UInt64) -> ShieldedSweepAvailability {
            .ready(ShieldedSweepPlan(amountCredits: credits, feeCredits: 1, inputCredits: credits + 1,
                                     remainingCredits: 0, followUpCredits: 0))
        }
        XCTAssertEqual(ShieldedTransferCoordinator.ceilingCredits(of: plan(2 * maximum), feeKind: .withdrawal), maximum)
        XCTAssertEqual(ShieldedTransferCoordinator.ceilingCredits(of: plan(2 * maximum), feeKind: .transfer), 2 * maximum)
        XCTAssertEqual(ShieldedTransferCoordinator.ceilingCredits(of: .insufficientForFee, feeKind: .withdrawal), 0)
        XCTAssertNil(ShieldedTransferCoordinator.ceilingCredits(of: .waitingForConfirmation(1), feeKind: .withdrawal))
        XCTAssertNil(ShieldedTransferCoordinator.ceilingCredits(of: .unavailable, feeKind: .withdrawal))
        XCTAssertEqual(LivePlatformSendFunding.check(amountDuffs: 1, against: .shieldedCeiling(0)), .aboveShieldedCeiling(0))
        // Any ceiling below one duff carries no amount: the fee words, on Send and at the coordinator.
        let tooLow = InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
        for ceiling: UInt64 in [0, 1, 999] {
            XCTAssertEqual(SendViewModel.shieldedSpendLimitMessage(ceiling, feeKind: .withdrawal), tooLow, "\(ceiling)")
            XCTAssertEqual(CoordinatorError.shieldedAmountExceedsBundle(ceiling).errorDescription, tooLow, "\(ceiling)")
        }
        XCTAssertNotEqual(CoordinatorError.shieldedAmountExceedsBundle(1_000).errorDescription, tooLow)
        let live = LivePlatformSendFunding()
        let above = await live.fundingCheck(
            route: .shieldedToCore, destination: destination(for: .shieldedToCore), amountDuffs: maximum / 1000 + 1,
            isMax: false)
        XCTAssertEqual(above, .unknown)
        XCTAssertEqual(ShieldedTransferCoordinator.maximumSpendCredits(feeKind: .withdrawal), maximum)
        for kind in [PlatformWalletManager.ShieldedFeeKind.transfer, .unshield, .shieldFromIdentity,
                     .identityTopUpFromPool, .tokenPurchaseFromPool] {
            XCTAssertNil(ShieldedTransferCoordinator.maximumSpendCredits(feeKind: kind), "\(kind)")
        }
        // The one range check old Send, Internal Transfer, the planner and the coordinator make: both bounds, inclusive.
        let minimum = IdentityWithdrawViewModel.minimumWithdrawalCredits
        func outside(_ credits: UInt64, _ kind: PlatformWalletManager.ShieldedFeeKind?) -> String? {
            ShieldedTransferCoordinator.withdrawalRangeError(credits, feeKind: kind)?.errorDescription
        }
        XCTAssertNil(outside(maximum, .withdrawal))
        XCTAssertNil(outside(minimum, .withdrawal))
        XCTAssertEqual(outside(maximum + 1, .withdrawal), IdentityWithdrawViewModel.maximumWithdrawalMessage)
        XCTAssertEqual(outside(minimum - 1, .withdrawal), IdentityWithdrawViewModel.minimumWithdrawalMessage)
        XCTAssertNil(outside(maximum + 1, .unshield))
        XCTAssertNil(outside(1, nil))
        XCTAssertEqual(CoordinatorError.withdrawalAboveMaximum.errorDescription,
                       IdentityWithdrawViewModel.maximumWithdrawalMessage)
        XCTAssertEqual(SendViewModel.shieldedSpendLimitMessage(maximum, feeKind: .withdrawal),
                       IdentityWithdrawViewModel.maximumWithdrawalMessage)
        XCTAssertEqual(SendViewModel.shieldedSpendLimitMessage(maximum, feeKind: .transfer),
                       SendViewModel.shieldedCeilingMessage(maximum))
    }

    func testCoreToShieldedReceivesIsMaxForTheWholeWalletDrain() async throws {
        let executor = makeExecutor()
        _ = await confirmSend(executor, try await prepare(executor, .coreToShielded, isMax: true))
        _ = await confirmSend(executor, try await prepare(executor, .coreToShielded))
        _ = await confirmSend(executor, try await prepare(executor, .coreToIdentity, isMax: true))

        XCTAssertEqual(twoStep.runs.map(\.route), [.coreToShielded, .coreToShielded, .coreToIdentity])
        XCTAssertEqual(twoStep.runs.map(\.isMax), [true, false, true], "the seam decides what Max means per route")
    }

    /// Every Core asset-lock send delivers the typed amount: the Core → Identity lock is the amount plus the top-up's
    /// Platform fee, which the estimate put into the fee Confirm showed. A Max pays the fee out of the balance: Max,
    /// the Platform fee and the lock's miner fee add up to the balance. Sending the same amount again (a Retry) locks
    /// the same value: the fee is added once per lock, never on top of an earlier one.
    func testCoreToIdentityLocksTheAmountPlusThePlatformFeeOnceForATypedAmountAndForMax() async throws {
        let platformFee = ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs
        let minerFee: UInt64 = 2_250
        let balance: UInt64 = 5_000_000
        balances.spendable = balance
        fees.estimate = .fee(platformFee + minerFee, assetLockMinerFee: minerFee)
        let max = balance - platformFee - maxLockFee
        let executor = makeExecutor()

        for (amount, isMax) in [(Self.amount, false), (Self.amount, false), (max, true)] {
            _ = await confirmSend(executor, try await prepare(executor, .coreToIdentity, amount: amount, isMax: isMax))
            let run = try XCTUnwrap(twoStep.runs.last)
            XCTAssertEqual(run.amount, amount, "the seam gets the typed amount")
            XCTAssertEqual(run.fee, platformFee, "the seam gets the Platform fee, without the lock's miner fee")
            XCTAssertEqual(
                LiveCoreTwoStepSend.identityTopUpLockDuffs(amountDuffs: run.amount, platformFeeDuffs: run.fee),
                amount + platformFee)
        }
        XCTAssertEqual(twoStep.runs.count, 3)
        XCTAssertEqual(max + platformFee + maxLockFee, balance, "Max leaves nothing behind but the lock's fee ceiling")
    }

    func testACoreToIdentityLockWhoseAmountPlusFeeOverflowsIsNotBuilt() {
        XCTAssertNil(LiveCoreTwoStepSend.identityTopUpLockDuffs(amountDuffs: .max, platformFeeDuffs: 1))
        XCTAssertEqual(LiveCoreTwoStepSend.identityTopUpLockDuffs(amountDuffs: .max - 1, platformFeeDuffs: 1), .max)
    }

    /// Balance 1_234_567_890 credits reads as 1_234_567 duffs; the fee 12_345_678 credits as 12_346 duffs; the
    /// planner's Max is floor((1_234_567_890 - 12_345_678) / 1000) = 1_222_222 duffs. In duffs 1_222_222 + 12_346 >
    /// 1_234_567, though the send fits in credits. Where the seam spends the whole balance itself, Max passes, and so
    /// does a route the SDK's preflight or shield capacity checks instead, typed or Max.
    func testMaxWithNonRoundCreditsPassesConfirmWhereTheSeamSpendsTheWholeBalance() async throws {
        balances.spendable = 1_234_567_890 / 1000
        fees.estimate = .fee((12_345_678 + 999) / 1000)
        let max: UInt64 = (1_234_567_890 - 12_345_678) / 1000
        let wholeBalanceRoutes: [SendRoute] = [
            .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
            .platformToCore, .platformToPlatform, .platformToShielded
        ]
        let executor = makeExecutor()
        for route in wholeBalanceRoutes {
            let prepared = try await prepare(executor, route, amount: max, isMax: true)
            XCTAssertTrue(prepared.isMax, "\(route)")
        }
        // A typed amount fits by the SDK's plan of the notes, its preflight or its capacity, in credits, not by the
        // duff aggregate.
        for route in wholeBalanceRoutes {
            let typed = try await prepare(executor, route, amount: max)
            XCTAssertFalse(typed.isMax, "\(route)")
        }
        await assertPrepareThrows(.platformToIdentity, .balanceNotEnough, amount: max, isMax: true)
    }

    /// The Core → Shielded Max is the drain preview's amount: the swept coins − pool fee − the drain's own L1 fee.
    /// The fee Confirm checks carries a pool-sized L1 fee with a margin, larger than the drain's, so amount + fee
    /// exceeds the balance. The drain spends the whole balance itself, so Max passes; a typed amount is still checked.
    func testCoreToShieldedMaxSizedLikeTheDrainPassesDespiteThePoolSizedL1Fee() async throws {
        let spendable: UInt64 = 5_000_000
        let poolSizedL1: UInt64 = 3_000
        let drainL1: UInt64 = 2_000
        balances.spendable = spendable
        fees.estimate = .fee(Self.twoStepFee + poolSizedL1, assetLockMinerFee: poolSizedL1)
        let drainMax = spendable - Self.twoStepFee - drainL1
        drainPreview.preview = CoreDrainPreview(candidateDuffs: spendable, recipientDuffs: drainMax)
        let executor = makeExecutor()

        let prepared = try await prepare(executor, .coreToShielded, amount: drainMax, isMax: true)

        XCTAssertTrue(prepared.isMax)
        XCTAssertEqual(prepared.amount, drainMax)
        await assertPrepareThrows(.coreToShielded, .balanceNotEnough, amount: drainMax)
    }

    /// Confirm shows the fee the drain takes from the coins it sweeps, the preview's candidate balance less the Max.
    /// Unconfirmed coins without an InstantSend lock count in the sendable balance but are not swept, so they are
    /// not shown as fee. A typed amount keeps the estimator's fee.
    func testCoreToShieldedMaxPreparesTheFeeTheDrainTakesFromTheCoinsItSweeps() async throws {
        let candidate: UInt64 = 5_000_000
        let unconfirmed: UInt64 = 700_000
        let poolSizedL1: UInt64 = 3_000
        let drainL1: UInt64 = 2_000
        balances.spendable = candidate + unconfirmed
        let estimated = Self.twoStepFee + poolSizedL1
        fees.estimate = .fee(estimated, assetLockMinerFee: poolSizedL1)
        let drainMax = candidate - Self.twoStepFee - drainL1
        drainPreview.preview = CoreDrainPreview(candidateDuffs: candidate, recipientDuffs: drainMax)
        let executor = makeExecutor()

        let max = try await prepare(executor, .coreToShielded, amount: drainMax, isMax: true)
        XCTAssertEqual(max.fee, candidate - drainMax)
        XCTAssertEqual(max.assetLockMinerFee, poolSizedL1)

        let typed = try await prepare(executor, .coreToShielded, amount: 1_000_000, isMax: false)
        XCTAssertEqual(typed.fee, estimated)

        // The drain is checked against the whole fee Confirm showed, miner fee included: Max + fee = the candidate.
        _ = await confirmSend(executor, max)
        let run = try XCTUnwrap(twoStep.runs.last)
        XCTAssertEqual(run.fee, candidate - drainMax)
        XCTAssertEqual(run.amount + run.fee, candidate)
        XCTAssertEqual(ExternalSendExecutor.twoStepBindingFee(typed), estimated - poolSizedL1,
                       "a typed amount keeps the reserve without the lock's miner fee")
    }

    /// The drain would now pay another amount than the Max (money arrived or left since Send planned it), or
    /// nothing: preparation refuses it, so Send plans Max again instead of Confirm showing the difference as fee.
    func testCoreToShieldedMaxTheDrainNoLongerPaysSendsBackToPlanMaxAgain() async {
        let drainMax: UInt64 = 4_000_000
        let executor = makeExecutor()
        for recipient in [drainMax + 300_000, drainMax - 300_000, nil] as [UInt64?] {
            drainPreview.preview = CoreDrainPreview(candidateDuffs: 5_000_000, recipientDuffs: recipient)
            do {
                _ = try await prepare(executor, .coreToShielded, amount: drainMax, isMax: true)
                XCTFail("recipient \(String(describing: recipient))")
            } catch {
                XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough, "\(String(describing: recipient))")
            }
        }
        // A network that offers no new drain (mainnet) is no Max to prepare either: Send plans it again and says why.
        drainPreview.preview = CoreDrainPreview(candidateDuffs: 5_000_000, recipientDuffs: drainMax)
        newDrainOffered = false
        let prompts = prompt.spendAmounts.count
        await assertPrepareThrows(.coreToShielded, .balanceNotEnough, amount: drainMax, isMax: true)
        XCTAssertEqual(prompt.spendAmounts.count, prompts, "refused before the PIN")
        XCTAssertFalse(CoreShieldedDrainService.isNewDrainOffered(on: .mainnet))
        XCTAssertTrue(CoreShieldedDrainService.isNewDrainOffered(on: .testnet))
        XCTAssertFalse(CoreShieldedDrainService.isNewDrainOffered(on: nil))
    }

    func testCoreToShieldedMaxWithAnUnreadableDrainPreviewBlocksConfirm() async {
        drainPreview.preview = nil
        let executor = makeExecutor()
        do {
            _ = try await prepare(executor, .coreToShielded, amount: 4_000_000, isMax: true)
            XCTFail("the fee the drain takes is unknown without its preview")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceUnavailable)
        }
    }

    func testMaxSendWhoseAmountIsSpendableMinusFeeIsNotRejected() async throws {
        let spendable: UInt64 = 5_000_000
        balances.spendable = spendable
        let max = spendable - Self.twoStepFee
        drainPreview.preview = CoreDrainPreview(candidateDuffs: spendable, recipientDuffs: max)
        let executor = makeExecutor()
        for route in creditRoutes + twoStepRoutes {
            // A Core lock to an Identity or Platform address keeps its own fee ceiling.
            let margin = [.coreToIdentity, .coreToPlatform].contains(route) ? maxLockFee : 0
            let prepared = try await prepare(executor, route, amount: max - margin, isMax: true)
            XCTAssertEqual(prepared.amount, max - margin, "\(route)")
            XCTAssertTrue(prepared.isMax, "\(route)")
        }
    }

    // MARK: - Identity source

    /// Scripts the identity figures: the binding fee and the identity balance, both in credits.
    /// The stored balance and Platform's report agree unless a test sets `identityNetwork.credits` after this.
    private func scriptIdentity(balance: UInt64? = identityBalance, fee: UInt64 = identityFee) {
        balances.spendable = balance
        identityNetwork.credits = balance
        fees.estimate = .fee(fee)
    }

    func testIdentityARefusedPromptOnConfirmsSendSendsNothing() async throws {
        scriptIdentity()
        await assertARefusedPromptSendsNothing(identityRoutes, amount: Self.identityAmount)
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    func testIdentityAsksForTheWholeDebitAtItsDashValueAndUsesNoOtherSeam() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            let prepared = try await prepare(executor, route, amount: Self.identityAmount)
            await assertAuthorized(executor, prepared)
        }

        let dashValue = AmountRules.dashValue(of: Self.identityAmount + Self.identityFee)
        XCTAssertEqual(AmountRules.dashValue(of: Self.identityAmount), 2_000_000)
        XCTAssertEqual(prompt.spendAmounts, identityRoutes.map { _ in dashValue },
                       "credits count at their DASH value for the biometric limit (spec 6.1), fee included")
        XCTAssertTrue(standard.prepareCalls.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
    }

    func testIdentityPrepareFreezesTheBindingFeeInCreditsAndSpendsNothing() async throws {
        let executor = makeExecutor()
        for route in identityRoutes {
            scriptIdentity(fee: Self.identityFee + UInt64(fees.calls.count))
            let prepared = try await prepare(executor, route, amount: Self.identityAmount)

            XCTAssertEqual(prepared.route, route)
            XCTAssertEqual(prepared.amount, Self.identityAmount)
            XCTAssertEqual(prepared.fee, Self.identityFee + UInt64(fees.calls.count - 1), "\(route): credits")
        }
        XCTAssertEqual(fees.calls.map(\.route), identityRoutes)
        XCTAssertEqual(fees.calls.map(\.amount), identityRoutes.map { _ in Self.identityAmount })
        XCTAssertTrue(identityCredits.runs.isEmpty, "prepare never spends")
        XCTAssertTrue(logged.isEmpty)
    }

    func testIdentityFeeUnavailableBlocksConfirm() async {
        scriptIdentity()
        fees.estimate = .unavailable
        for route in identityRoutes {
            await assertPrepareThrows(route, .feeUnavailable, amount: Self.identityAmount)
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    func testIdentityBalanceIsReadFromTheIdentitySource() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            _ = try await prepare(executor, route, amount: Self.identityAmount)
        }

        XCTAssertEqual(balances.reads, identityRoutes.map { _ in .identity },
                       "the re-check counts the Current identity's credits, never Core or Platform")
    }

    func testIdentityBindingFeeNoLongerFittingTheCreditBalanceIsBalanceNotEnough() async {
        scriptIdentity(balance: Self.identityAmount + Self.identityFee - 1)
        for route in identityRoutes {
            await assertPrepareThrows(route, .balanceNotEnough, amount: Self.identityAmount)
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
        XCTAssertTrue(logged.isEmpty)
    }

    func testIdentityRecheckCountsCreditsNotDuffs() async {
        // The same figures read as duffs would pass: 2,000,000,000 credits against a 5,000,000 balance does not fit.
        scriptIdentity(balance: 5_000_000)
        for route in identityRoutes {
            await assertPrepareThrows(route, .balanceNotEnough, amount: Self.identityAmount)
        }
    }

    func testIdentityAmountLeavingTheDashPayReserveWarnsButStillPrepares() async throws {
        let reserve = IdentityCreditBalance.lowBalance
        let executor = makeExecutor()
        // Exactly fitting (nothing left) and one credit short of the reserve: both are okWithReserveWarning.
        for balance in [Self.identityAmount + Self.identityFee, Self.identityAmount + Self.identityFee + reserve - 1] {
            scriptIdentity(balance: balance)
            XCTAssertEqual(
                AmountRules.check(
                    amount: Self.identityAmount, source: .identity, balance: balance, fee: Self.identityFee),
                .okWithReserveWarning)
            for route in identityRoutes {
                let prepared = try await prepare(executor, route, amount: Self.identityAmount)
                XCTAssertEqual(prepared.amount, Self.identityAmount, "reserve warning is no blocker: \(route)")
            }
        }
    }

    /// AC-09: a Max keeps the reserve. When the identity's credits fell after Send planned it, a Max that still fits
    /// but would dip into the reserve is refused, so Send plans Max again; a typed amount in the same state warns.
    func testAnIdentityMaxThatWouldDipIntoTheReserveIsRefusedOnEveryRoute() async throws {
        let reserve = IdentityCreditBalance.lowBalance
        guard case .amount(let max) = AmountRules.identityMax(
            balanceCredits: Self.identityBalance, feeCredits: Self.identityFee)
        else { return XCTFail("identity Max is available") }
        scriptIdentity(balance: max + Self.identityFee + reserve - 1)
        let executor = makeExecutor()
        for route in identityRoutes {
            await assertPrepareThrows(route, .balanceNotEnough, amount: max, isMax: true)
            let typed = try await prepare(executor, route, amount: max)
            XCTAssertFalse(typed.isMax, "\(route)")
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    /// O63 / O80: an Identity Max goes at dispatch only while Platform's balance for the prepared identity still
    /// keeps the reserve; a lower balance, or one Platform does not report, sends nothing and returns to Send, even
    /// while the stored balance is still high (credits spent on another device). A typed amount in the same state is
    /// sent.
    func testAnIdentityMaxIsRefusedAtDispatchWhenTheBalanceNoLongerKeepsTheReserve() async throws {
        let reserve = IdentityCreditBalance.lowBalance
        guard case .amount(let max) = AmountRules.identityMax(
            balanceCredits: Self.identityBalance, feeCredits: Self.identityFee)
        else { return XCTFail("identity Max is available") }
        for lowered in [max + Self.identityFee + reserve - 1, nil] as [UInt64?] {
            for route in identityRoutes {
                scriptIdentity()
                let executor = makeExecutor()
                let prepared = try await prepare(executor, route, amount: max, isMax: true)
                identityNetwork.credits = lowered
                let outcome = await confirmSend(executor, prepared)
                guard case .notSent(.balanceChanged) = outcome else {
                    return XCTFail("\(route) \(String(describing: lowered)): got \(outcome)")
                }
            }
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
        XCTAssertEqual(Set(identityNetwork.reads), [Self.identityA], "the prepared identity's balance is read")

        scriptIdentity()
        let executor = makeExecutor()
        let typed = try await prepare(executor, .identityToCore, amount: max)
        scriptIdentity(balance: max + Self.identityFee + reserve - 1)
        _ = await confirmSend(executor, typed)
        XCTAssertEqual(identityCredits.runs.count, 1, "a typed amount is only warned")
    }

    func testIdentityUnreadableBalanceOrNoCurrentIdentityBlocksConfirmBeforeAnythingIsBuilt() async {
        scriptIdentity(balance: nil)
        for route in identityRoutes {
            await assertPrepareThrows(route, .balanceUnavailable, amount: Self.identityAmount)
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
        XCTAssertTrue(standard.prepareCalls.isEmpty)
        XCTAssertTrue(logged.isEmpty)
    }

    func testIdentitySendRunsTheFrozenPreparedRouteInsidePreauthorized() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            _ = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
        }

        XCTAssertEqual(identityCredits.runs.map(\.route), identityRoutes)
        for (index, route) in identityRoutes.enumerated() {
            let run = identityCredits.runs[index]
            XCTAssertEqual(run.destination, destination(for: route))
            XCTAssertEqual(run.identityId, Self.identityA, "the seam gets the identity prepared for")
            XCTAssertEqual(run.amountCredits, Self.identityAmount, "the seam gets credits, as prepared")
            XCTAssertEqual(run.feeCredits, Self.identityFee, "the run carries the fee Confirm showed")
            XCTAssertFalse(run.isMax)
        }
        XCTAssertEqual(identityCredits.sawPreauthorized, identityRoutes.map { _ in true },
                       "the user authenticated on Confirm's Send; the identity path must not prompt again")
        XCTAssertEqual(prompt.spendAmounts.count, identityRoutes.count, "one prompt per send, on Confirm's Send")
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    func testIdentityToCoreAcceptsAP2SHPayoutAddress() async throws {
        scriptIdentity()
        let p2sh = Destination(type: .coreAddress, text: "7h9dhRvmgdg3cUng5kAsT3sn8mdd9eYYCz")
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .identityToCore, destination: p2sh, amount: Self.identityAmount, isMax: false, sweepCredits: nil)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isSent(outcome), "\(outcome)")
        XCTAssertEqual(identityCredits.runs.first?.destination, p2sh, "Platform accepts P2SH output scripts")
    }

    func testIdentityCompletedIsSentOncePerRoute() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            let before = logged.count
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isSent(outcome), "\(route): \(outcome)")
            XCTAssertEqual(logged.count - before, 1, "one outcome line per send: \(route)")
            XCTAssertTrue(logged.last.map(isSent) ?? false)
        }
    }

    func testIdentityTransitionPendingIsInFlight() async throws {
        scriptIdentity()
        identityCredits.result = .unconfirmed
        let executor = makeExecutor()
        for route in identityRoutes {
            let before = logged.count
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isInFlight(outcome), "\(route): \(outcome)")
            XCTAssertEqual(logged.count - before, 1)
            XCTAssertTrue(logged.last.map(isInFlight) ?? false)
        }
    }

    /// A failure before the broadcast is not sent with its reason: SDK refusals Rust classes not sent, and the app's
    /// own refusal; the same SDK refusals unclassified prove nothing (`testIdentityUnclassifiedFailureIsInFlight`).
    func testIdentityFailureBeforeBroadcastIsNotSentWithTheMappedReason() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let cases: [(Error, String)] = [
            (PlatformWalletError.signingKeyUnavailable("k", payment: notSent), "signingKeyUnavailable"),
            (PlatformWalletError.transactionBroadcastRejected("r", payment: notSent), "rejected"),
            (CoordinatorError.noWallet, "failed")
        ]
        for route in identityRoutes {
            let before = logged.count
            for (error, reason) in cases {
                identityCredits.result = .failed(error, handedOver: false)
                let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
                XCTAssertTrue(isNotSent(outcome, reason), "\(route) \(error): \(outcome)")
                XCTAssertTrue(logged.last.map { isNotSent($0, reason) } ?? false)
            }
            XCTAssertEqual(logged.count - before, cases.count)
        }
    }

    func testIdentityUnclassifiedFailureIsInFlight() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for error in [PlatformWalletError.signingKeyUnavailable("k"), .transactionBroadcastRejected("r")] {
            identityCredits.result = .failed(error, handedOver: false)
            for route in identityRoutes {
                let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
                XCTAssertTrue(isInFlight(outcome), "\(route) \(error): \(outcome)")
            }
        }
    }

    func testIdentityRejectionAfterHandoverIsInFlight() async throws {
        scriptIdentity()
        identityCredits.result = .failed(PlatformWalletError.transactionBroadcastRejected("r"), handedOver: true)
        let executor = makeExecutor()
        for route in identityRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isInFlight(outcome), "handed over, a rejection proves nothing: \(route): \(outcome)")
        }
    }

    func testIdentityUnprovenFailureIsInFlight() async throws {
        scriptIdentity()
        identityCredits.result = .failed(NSError(domain: "unmapped", code: 1), handedOver: false)
        let executor = makeExecutor()
        for route in identityRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isInFlight(outcome), "any doubt is inFlight (ADR-0040): \(route): \(outcome)")
        }
    }

    func testIdentityNotStartedIsNotSentFailed() async throws {
        scriptIdentity()
        identityCredits.result = .notStarted
        let executor = makeExecutor()
        for route in identityRoutes {
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isNotSent(outcome, "failed"), "no Current identity or signer at send: \(route): \(outcome)")
        }
    }

    func testIdentityBelowMinimumAmountRefusalIsNotSentBelowMinimum() async throws {
        scriptIdentity()
        identityCredits.result = .failed(MinimumAmountRefusal(minimumCredits: 1_000_000), handedOver: false)
        let executor = makeExecutor()
        for route in identityRoutes {
            let before = logged.count
            let outcome = await confirmSend(executor, try await prepare(executor, route, amount: Self.identityAmount))
            XCTAssertTrue(isNotSent(outcome, "belowMinimum"), "\(route): \(outcome)")
            XCTAssertEqual(logged.count - before, 1)
        }
    }

    func testIdentityDiscardSpendsNothingAndSendAfterwardsIsNotSentFailed() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in identityRoutes {
            let prepared = try await prepare(executor, route, amount: Self.identityAmount)
            let linesBefore = logged.count
            executor.discard(prepared)
            XCTAssertEqual(logged.count, linesBefore, "Cancel on Confirm is not an outcome: \(route)")

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isNotSent(outcome, "failed"), "\(route): \(outcome)")
            XCTAssertEqual(logged.count, linesBefore + 1, "one outcome line per send: \(route)")
        }
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    func testIdentityMaxCarriesIsMaxAndTheAmountAboveTheReserveIsNotRejected() async throws {
        scriptIdentity()
        guard case .amount(let max) = AmountRules.identityMax(
            balanceCredits: Self.identityBalance, feeCredits: Self.identityFee)
        else { return XCTFail("identity Max is available") }
        let executor = makeExecutor()
        for route in identityRoutes {
            let plain = try await prepare(executor, route, amount: Self.identityAmount)
            let prepared = try await prepare(executor, route, amount: max, isMax: true)
            XCTAssertFalse(plain.isMax, "\(route)")
            XCTAssertTrue(prepared.isMax, "\(route)")
            XCTAssertEqual(prepared.amount, max, "\(route)")

            _ = await confirmSend(executor, plain)
            _ = await confirmSend(executor, prepared)
        }

        XCTAssertEqual(identityCredits.runs.map(\.isMax), identityRoutes.flatMap { _ in [false, true] })
        XCTAssertEqual(identityCredits.runs.filter(\.isMax).map(\.amountCredits), identityRoutes.map { _ in max })
    }

    // MARK: - Live adapters through their real code
    //
    // The Live adapters run here as shipped, up to the SDK edge. Building, signing and broadcasting need a funded SDK
    // wallet and the network, which a unit-test host does not have (docs/features/external-send, Test coverage), so
    // these cover the branches that end before the wallet: destination decoding, amount overflow, the withdrawal
    // minimum, and how the executor reports them.

    private func isFailure(_ result: CoreTwoStepResult, matching match: (Error) -> Bool, recorded: Bool) -> Bool {
        guard case let .failed(error, assetLockRecorded) = result else { return false }
        return match(error) && assetLockRecorded == recorded
    }

    private func isNoShieldedAddress(_ error: Error) -> Bool {
        if case .noShieldedAddress? = error as? CoordinatorError { return true }
        return false
    }

    private func isFailure(_ result: CreditsSendResult, matching match: (Error) -> Bool, handedOver: Bool) -> Bool {
        guard case let .failed(error, wasHandedOver) = result else { return false }
        return match(error) && wasHandedOver == handedOver
    }

    func testLiveCoreToShieldedRefusesANonShieldedRecipientBeforeAnyLockAlsoOnMax() async {
        let live = LiveCoreTwoStepSend()
        let notShielded = Destination(type: .shieldedAddress, text: Self.coreAddress)
        for isMax in [false, true] {
            let result = await live.run(
                route: .coreToShielded, destination: notShielded, amount: Self.amount, bindingFeeDuffs: 1,
                lockMinerFeeDuffs: 0, isMax: isMax, paysCurrentIdentity: false)
            let refused = isFailure(result, matching: isNoShieldedAddress, recorded: false)
            XCTAssertTrue(refused, "isMax \(isMax): \(result)")
        }
    }

    /// The Core → Identity send counts as a funding call, taken before it reads the wallet, so while a removal reloads
    /// the wallet it is refused before anything is built.
    func testLiveCoreToIdentityIsRefusedBeforeAnythingIsBuiltWhileAWalletReloads() async {
        let registry = ShieldedAssetLocksInFlight.shared
        guard registry.beginRemoval() == .admitted else {
            return XCTFail("the shared registry has activity left over")
        }
        let result = await LiveCoreTwoStepSend().run(
            route: .coreToIdentity, destination: destination(for: .coreToIdentity), amount: Self.amount,
            bindingFeeDuffs: Self.twoStepFee, lockMinerFeeDuffs: 0, isMax: false, paysCurrentIdentity: true)
        registry.endRemoval()

        let refused = isFailure(result, matching: {
            if case .walletReloading? = $0 as? CoordinatorError { return true }
            return false
        }, recorded: false)
        XCTAssertTrue(refused, "\(result)")
        XCTAssertFalse(registry.hasActivity, "a refused send leaves no funding call counted")
    }

    /// The seam converts only the amount: no route holds the binding fee back any more (the Platform to Core
    /// withdrawal adds its own fee, #1606).
    func testLiveCreditSendRefusesAnAmountThatOverflowsInCredits() async {
        let live = LiveShieldedPlatformSend()
        for route in coordinatorRoutes {
            let result = await live.run(
                route: route, destination: destination(for: route), amount: .max, bindingFeeDuffs: 1,
                isMax: false, shieldedPlan: nil)
            let invalidAmount = isFailure(result, matching: {
                if case .invalidAmount? = $0 as? PlatformAddressSyncCoordinator.SendError { return true }
                return false
            }, handedOver: false)
            XCTAssertTrue(invalidAmount, "\(route): \(result)")
        }
    }

    func testLiveCreditSendRefusesANonShieldedRecipientOnTheShieldedRoutes() async {
        let live = LiveShieldedPlatformSend()
        let notShielded = Destination(type: .shieldedAddress, text: Self.coreAddress)
        for route in [SendRoute.shieldedToShielded, .platformToShielded] {
            let result = await live.run(
                route: route, destination: notShielded, amount: Self.amount, bindingFeeDuffs: 1, isMax: true, shieldedPlan: nil)
            let refused = isFailure(result, matching: isNoShieldedAddress, handedOver: false)
            XCTAssertTrue(refused, "\(route): \(result)")
        }
    }

    func testLiveCreditSendRefusesAnIdentityIdThatIsNotThirtyTwoBytesBeforeTheTopUp() async {
        let live = LiveShieldedPlatformSend()
        for text in ["identity-id-recipient", Self.coreAddress] {
            let result = await live.run(
                route: .shieldedToIdentity, destination: Destination(type: .identityID, text: text),
                amount: Self.amount, bindingFeeDuffs: 1, isMax: false, shieldedPlan: nil)
            let refused = isFailure(result, matching: {
                if case .invalidDestination? = $0 as? PlatformAddressSyncCoordinator.SendError { return true }
                return false
            }, handedOver: false)
            XCTAssertTrue(refused, "\(text): \(result)")
        }
    }

    /// The executor over the Live two-step and credit adapters: refusals before the SDK edge are not sent, with
    /// Retry, and the withdrawal minimum stops a send at preparation, before the Live seam.
    func testTheExecutorReportsLiveRefusalsBeforeTheSDKEdgeAsNotSent() async throws {
        let executor = ExternalSendExecutor(
            standardSend: standard, paymentRequestSend: paymentRequest, twoStep: LiveCoreTwoStepSend(),
            creditsSend: LiveShieldedPlatformSend(), identityTopUp: identityTopUp, identityCredits: identityCredits,
            fees: fees, balances: balances, drainPreview: drainPreview, platformFunding: platformFunding,
            shieldedPlans: shieldedPlans, isNewDrainOffered: { true }, prompt: prompt,
            logOutcome: { [unowned self] in logged.append($0); loggedLines.append($1) },
            lockQuote: { _ in .priced(feeDuffs: 500) }, assetLockRefusal: { _, _, _, _ in nil })
        let notShielded = Destination(type: .shieldedAddress, text: Self.coreAddress)
        let cases: [(SendRoute, Bool)] = [
            (.coreToShielded, false), (.coreToShielded, true), (.platformToShielded, false),
            (.shieldedToIdentity, false)
        ]
        for (route, isMax) in cases {
            let prepared = try await executor.prepare(
                route: route, destination: notShielded, amount: Self.amount, isMax: isMax, sweepCredits: nil)
            let outcome = await confirmSend(executor, prepared)
            XCTAssertTrue(isNotSent(outcome, "failed"), "\(route) isMax \(isMax): \(outcome)")
        }
        do {
            _ = try await executor.prepare(
                route: .shieldedToCore, destination: destination(for: .shieldedToCore), amount: 1, isMax: false,
                sweepCredits: nil)
            XCTFail("a withdrawal below the minimum was prepared")
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .balanceNotEnough)
        }
    }

    // MARK: - A send that already took the plan, and the context it was prepared under

    func testASecondSendWhileTheFirstIsInFlightAndAfterItIsInFlightAndTheSeamRunsOnce() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore)
        var release: CheckedContinuation<Void, Never>?
        credits.suspension = { await withCheckedContinuation { release = $0 } }

        let first = Task { await confirmSend(executor, prepared) }
        while release == nil { await Task.yield() }
        let second = await confirmSend(executor, prepared)
        XCTAssertTrue(isInFlight(second), "\(second)")

        release?.resume()
        let firstOutcome = await first.value
        guard case .sent = firstOutcome else { return XCTFail("\(firstOutcome)") }
        let third = await confirmSend(executor, prepared)
        XCTAssertTrue(isInFlight(third), "\(third)")
        XCTAssertEqual(credits.runs.count, 1)
    }

    func testASendAfterADiscardIsNotSentWithRetry() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore)
        executor.discard(prepared)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertTrue(credits.runs.isEmpty)
    }

    func testASendIsRefusedWhenTheWalletOrNetworkChangedSincePrepare() async throws {
        let executor = makeExecutor()
        for changed in [
            ExternalSendContext(walletId: Data([2]), network: .testnet),
            ExternalSendContext(walletId: Data([1]), network: .mainnet),
            // Switched away and back while the send was prepared (A → B → A): same wallet and network, newer generation.
            ExternalSendContext(walletId: Data([1]), network: .testnet, generation: 2)
        ] {
            context = ExternalSendContext(walletId: Data([1]), network: .testnet)
            let prepared = try await prepare(executor, .platformToCore)
            context = changed

            let outcome = await confirmSend(executor, prepared)

            XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        }
        XCTAssertTrue(credits.runs.isEmpty, "nothing reaches the seam")
    }

    /// The balance checked at prepare was identity A's; a send after the Current identity became B would spend B's.
    func testAnIdentitySendIsRefusedWhenTheCurrentIdentityChangedSincePrepare() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for changed in [Data(repeating: 0xB2, count: 32), nil] {
            for route in identityRoutes {
                currentIdentityId = Self.identityA
                let prepared = try await prepare(executor, route, amount: Self.identityAmount)
                currentIdentityId = changed

                let outcome = await confirmSend(executor, prepared)

                XCTAssertTrue(isNotSent(outcome, "failed"), "\(route) to \(String(describing: changed)): \(outcome)")
            }
        }
        XCTAssertTrue(identityCredits.runs.isEmpty, "nothing reaches the seam")
    }

    func testAnIdentitySendPreparedWithoutACurrentIdentityIsRefused() async throws {
        scriptIdentity()
        currentIdentityId = nil
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .identityToCore, amount: Self.identityAmount)

        let outcome = await confirmSend(executor, prepared)

        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    func testASendUnderTheContextItWasPreparedUnderIsDispatched() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToCore)

        let outcome = await confirmSend(executor, prepared)

        guard case .sent = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(credits.runs.count, 1)
    }

    // MARK: - A Platform address of the other network

    /// The recipient of a Core to Platform lock: an address of either family, of a key form and of the running network.
    func testACoreLockPaysOnlyAKeyFormAddressOfTheRunningNetwork() {
        let running = WalletEnvironment.isMainnet
        func recipient(_ text: String) -> Data? {
            LiveCoreTwoStepSend.platformRecipient(of: Destination(type: .platformAddress, text: text))?.storageBytes
        }
        XCTAssertEqual(recipient(PlatformAddressSample.p2pkh(isMainnet: running)),
                       Data([0x00]) + PlatformAddressSample.hash20)
        XCTAssertEqual(recipient(PlatformAddressSample.p2pqkh(isMainnet: running)),
                       Data([0x02]) + PlatformAddressSample.hash32)
        for refused in [
            PlatformAddressSample.p2sh(isMainnet: running), PlatformAddressSample.p2pqsh(isMainnet: running),
            PlatformAddressSample.p2pkh(isMainnet: !running), PlatformAddressSample.p2pqkh(isMainnet: !running)
        ] {
            XCTAssertNil(recipient(refused), refused)
        }
    }

    // MARK: - A Platform address the network does not credit (ADR-0102)

    private static let toPlatform: [SendRoute] = [
        .coreToPlatform, .shieldedToPlatform, .platformToPlatform, .identityToPlatform
    ]
    private static let classicalRecipient = Destination(
        type: .platformAddress, text: PlatformAddressSample.p2pkh(isMainnet: false))
    private static let postQuantumRecipient = Destination(
        type: .platformAddress, text: PlatformAddressSample.p2pqkh(isMainnet: false))

    private func prepare(
        _ executor: ExternalSendExecutor, _ route: SendRoute, to destination: Destination
    ) async throws -> PreparedExternalSend {
        try await executor.prepare(
            route: route, destination: destination,
            amount: route.source == .identity ? Self.identityAmount : Self.amount, isMax: false, sweepCredits: nil)
    }

    private var platformRuns: Int { twoStep.runs.count + credits.runs.count + identityCredits.runs.count }

    /// Continue refuses it on every route, with the refusal's own words, and nothing is prepared.
    func testContinueRefusesARecipientTheNetworkDoesNotCredit() async {
        scriptIdentity()
        let executor = makeExecutor()
        let table: [(Destination, UInt32?, PlatformRecipientPolicy.Refusal)] = [
            (Self.classicalRecipient, 16, .retired), (Self.postQuantumRecipient, 15, .notActiveYet),
            (Self.postQuantumRecipient, nil, .versionUnknown)
        ]
        for (destination, version, refusal) in table {
            protocolVersion = version
            for route in Self.toPlatform {
                do {
                    _ = try await prepare(executor, route, to: destination)
                    XCTFail("\(route) prepared a \(refusal) recipient")
                } catch {
                    guard case .refused(.platformRecipient(refusal))? = error as? ExternalSendError else {
                        return XCTFail("\(route): \(error)")
                    }
                }
            }
        }
    }

    /// The network reaches protocol 16 while Confirm is open: refused before the PIN. While the prompt is up: the
    /// send refuses after it. No seam runs either way.
    func testARecipientRetiredSinceContinueIsRefusedBeforeAndAfterThePrompt() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for route in Self.toPlatform {
            protocolVersion = 15
            let beforePrompt = try await prepare(executor, route, to: Self.classicalRecipient)
            protocolVersion = 16
            await assertRefusedBeforeThePrompt(executor, beforePrompt, "platformRecipient.retired")

            protocolVersion = 15
            let duringPrompt = try await prepare(executor, route, to: Self.classicalRecipient)
            prompt.whileUp = { [unowned self] in protocolVersion = 16 }
            await assertAuthorized(executor, duringPrompt)
            prompt.whileUp = nil
            let outcome = await executor.send(duringPrompt)
            XCTAssertTrue(isNotSent(outcome, "platformRecipient.retired"), "\(route): \(outcome)")
        }
        XCTAssertEqual(platformRuns, 0)
    }

    /// Each family goes out on every route on the network that credits it.
    func testARecipientTheNetworkCreditsIsSentOnEveryRoute() async throws {
        scriptIdentity()
        let executor = makeExecutor()
        for (destination, version) in [(Self.classicalRecipient, 15), (Self.postQuantumRecipient, 16)]
            as [(Destination, UInt32)] {
            protocolVersion = version
            for route in Self.toPlatform {
                let outcome = await confirmSend(executor, try await prepare(executor, route, to: destination))
                XCTAssertTrue(isSent(outcome), "\(route) at \(version): \(outcome)")
            }
        }
        XCTAssertEqual(platformRuns, 2 * Self.toPlatform.count)
    }

    // MARK: - A Shielded destination of the other network

    private func shieldedText(mainnet: Bool) throws -> String {
        let payload = Data([0x10] + Array(repeating: 0x07, count: 43))
        return try XCTUnwrap(Bech32m.encode(hrp: Bech32m.platformHrp(mainnet: mainnet), data: payload))
    }

    func testAShieldedDestinationOfTheOtherNetworkIsRefusedBeforeTheCoordinatorIsBuilt() async throws {
        let running = WalletEnvironment.isMainnet
        XCTAssertNotNil(ShieldedDestination.raw43(try shieldedText(mainnet: running)))
        XCTAssertNil(ShieldedDestination.raw43(try shieldedText(mainnet: !running)))

        var coordinatorsBuilt = 0
        let twoStep = LiveCoreTwoStepSend(makeCoordinator: {
            coordinatorsBuilt += 1
            return ShieldedTransferCoordinator()
        })
        let other = Destination(type: .shieldedAddress, text: try shieldedText(mainnet: !running))
        for isMax in [false, true] {
            let result = await twoStep.run(
                route: .coreToShielded, destination: other, amount: Self.amount, bindingFeeDuffs: 0, lockMinerFeeDuffs: 0, isMax: isMax,
                paysCurrentIdentity: false)
            guard case .failed(_, let recorded) = result else { return XCTFail("\(result)") }
            XCTAssertFalse(recorded)
        }
        XCTAssertEqual(coordinatorsBuilt, 0)
    }

    // MARK: - Confirm's Send: every refusal that needs no PIN before its prompt, and again after it (ADR-0093)

    /// Each check of Confirm's Send refuses before the prompt: no PIN, the outcome in its own words, one outcome line,
    /// and no seam runs.
    func testEveryCheckOfConfirmsSendRefusesBeforeThePromptWithOneLine() async throws {
        let sendInFlightCode = 13
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10
        let rows: [(String, SendRoute, Bool, Error, String)] = [
            ("send slot", .coreToShielded, false, walletSendError(sendInFlightCode), "earlierPaymentPending"),
            ("offline", .coreToIdentity, false, walletSendError(offlineCode), "offline"),
            ("removal reloading", .coreToShielded, true, CoordinatorError.walletReloading, "failed"),
            ("input limit", .coreToIdentity, false, AssetLockInputLimit.TooManyInputsError(
                check: AssetLockInputLimit.Check(amountDuffs: Self.amount, inputBudget: 1)), "failed"),
        ]
        for (name, route, isMax, error, reason) in rows {
            let prepared = try await prepare(executor, route, isMax: isMax)
            lockRefusals = [error]
            await assertRefusedBeforeThePrompt(executor, prepared, reason)
            XCTAssertEqual(twoStep.refusalChecks, 0, "\(name): the sync gate refuses before any read")
        }

        let drainMax = try await prepare(executor, .coreToShielded, isMax: true)
        twoStep.refusalsBeforeSend = [CoordinatorError.drainBalanceChanged]
        await assertRefusedBeforeThePrompt(executor, drainMax, "balanceChanged")

        let shield = try await prepare(executor, .platformToShielded)
        credits.refusalsBeforeSend = [CoordinatorError.platformShieldCapacityChanged(maxShieldableCredits: 1)]
        await assertRefusedBeforeThePrompt(executor, shield, "failed")

        let sweep = try await prepare(executor, .shieldedToCore, isMax: true)
        credits.refusalsBeforeSend = [MaxNotConfirmedAtSend(underlying: CoordinatorError.shieldedSweepChanged)]
        await assertRefusedBeforeThePrompt(executor, sweep, "balanceChanged")

        let belowMinimum = try await prepare(executor, .coreToIdentity, amount: 1)
        await assertRefusedBeforeThePrompt(executor, belowMinimum, "belowMinimum")

        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
    }

    func testARoutedSendPreparedOnlineRefusesOfflineBeforeThePrompt() async throws {
        let executor = makeExecutor()
        for route in shieldedCoordinatorRoutes + platformCoordinatorRoutes + identityTopUpRoutes + identityRoutes {
            isOffline = false
            if route.source == .identity { scriptIdentity() } else { balances.spendable = Self.amount * 10 }
            let prepared = try await prepare(
                executor, route, amount: route.source == .identity ? Self.identityAmount : Self.amount)
            isOffline = true
            await assertRefusedBeforeThePrompt(executor, prepared, "offline")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    /// The funds Continue checked are checked again: gone while Confirm was open, a typed amount fails with nothing
    /// sent and no PIN. The routes the SDK's preflight or shield capacity checks are in
    /// `testAPlatformFundingStepNoLongerMetRefusesBeforeThePrompt` and `testTheCreditSeamRoutesItsChecksToTheSendsReaders`.
    func testFundsGoneSinceContinueRefuseBeforeThePromptOnEveryCheckedRoute() async throws {
        let executor = makeExecutor()
        let routes: [SendRoute] = [.coreToShielded, .coreToIdentity, .platformToIdentity] + identityRoutes
        for route in routes {
            if route.source == .identity { scriptIdentity() } else { balances.spendable = Self.amount * 10 }
            let prepared = try await prepare(
                executor, route, amount: route.source == .identity ? Self.identityAmount : Self.amount)
            balances.spendable = 0
            await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
        XCTAssertTrue(identityTopUp.runs.isEmpty)
        XCTAssertTrue(identityCredits.runs.isEmpty)
    }

    /// The route's own funding step, not only the aggregate balance, refuses before the prompt.
    func testAPlatformFundingStepNoLongerMetRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10

        let transfer = try await prepare(executor, .platformToPlatform)
        platformFunding.transfer = .notFundable
        await assertRefusedBeforeThePrompt(executor, transfer, "failed")

        platformFunding.transfer = .fundable
        let transferMax = try await prepare(executor, .platformToPlatform, isMax: true)
        platformFunding.transfer = .notFundable
        await assertRefusedBeforeThePrompt(executor, transferMax, "balanceChanged")

        let topUp = try await prepare(executor, .platformToIdentity)
        platformFunding.identity = .unknown
        await assertRefusedBeforeThePrompt(executor, topUp, "failed")

        let withdrawal = try await prepare(executor, .platformToCore)
        platformFunding.withdrawal = .notFundable
        await assertRefusedBeforeThePrompt(executor, withdrawal, "failed")

        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    func testCoinsThatNoLongerCoverTheShieldedLockRefuseBeforeThePrompt() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToShielded)
        lockQuoteAnswer = .cannotCover
        await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    func testAPreflightFeeThatRoseSinceContinueRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10
        for route in [SendRoute.platformToCore, .platformToPlatform] {
            let prepared = try await prepare(executor, route)
            let higher = SendFundingCheck.withdrawal(.answer(
                Self.amount * 1000, canWithdraw: true, feeCredits: (prepared.fee + 1) * 1000))
            if route == .platformToCore { platformFunding.withdrawal = higher } else { platformFunding.transfer = higher }
            await assertRefusedBeforeThePrompt(executor, prepared, "failed")
            XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(route): \(loggedLines)")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// Every route the estimator prices again refuses a fee above the confirmed one before the prompt, and lets a
    /// lower one through with the confirmed figures (the SDK's preflight: `testAPreflightFeeThatRoseSinceContinueRefusesBeforeThePrompt`).
    func testAFeeAboveTheConfirmedOneRefusesBeforeThePromptOnEveryPricedRoute() async throws {
        let executor = makeExecutor()
        let priced: [SendRoute] = [.coreToShielded, .coreToIdentity, .platformToShielded, .platformToIdentity]
            + identityRoutes
        for route in priced {
            let fee = route.source == .identity ? Self.identityFee : Self.twoStepFee
            let amount = route.source == .identity ? Self.identityAmount : Self.amount
            for (change, rose) in [(fee + 1, true), (fee - 1, false)] {
                if route.source == .identity { scriptIdentity(fee: fee) } else {
                    balances.spendable = Self.amount * 10
                    fees.estimate = .fee(fee)
                }
                let prepared = try await prepare(executor, route, amount: amount)
                fees.estimate = .fee(change)
                if rose {
                    let asked = prompt.spendAmounts.count
                    await assertRefusedBeforeThePrompt(executor, prepared, "failed")
                    XCTAssertEqual(prompt.spendAmounts.count, asked, "\(route)")
                    XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(route): \(loggedLines)")
                } else {
                    await assertAuthorized(executor, prepared)
                    XCTAssertEqual(prepared.fee, fee, "\(route): the confirmed fee stays")
                }
            }
        }
    }

    func testALockMinerFeeAboveTheConfirmedCeilingRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        lockFeeQuote = 500
        let prepared = try await prepare(executor, .coreToShielded)
        lockFeeQuote = 501
        await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(loggedLines)")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// The wallet-wide miner estimate of the Current identity's own Core top-up rises with any new coin, and the SDK
    /// holds that top-up to no ceiling, so it refuses nothing.
    func testARisenMinerEstimateDoesNotRefuseACoreTopUpOfTheCurrentIdentity() async throws {
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10
        fees.estimate = .fee(Self.twoStepFee, assetLockMinerFee: 500)
        let prepared = try await prepareTopUp(executor, of: Self.identityA)
        fees.estimate = .fee(Self.twoStepFee + 100, assetLockMinerFee: 600)
        await assertAuthorized(executor, prepared)
        XCTAssertEqual(prompt.spendAmounts, [Self.amount + Self.twoStepFee])
    }

    /// Someone else's identity is topped up through a lock the SDK holds to the confirmed miner fee
    /// (`toOtherIdentity`): a fee that rose since Continue refuses before the prompt, as on the other held routes. Which
    /// one it is, is Send's read (`destinationOwner`), verified at Continue.
    func testACoreTopUpOfSomeoneElsesIdentityWhoseMinerFeeRoseRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10
        lockFeeQuote = 500
        let prepared = try await prepareTopUp(executor, of: Self.identityB)
        lockFeeQuote = 501
        await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(loggedLines)")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// Send's read of whose the identity is (`destinationOwner`) is the send's one decision: the prepared send and the
    /// seam's branch (own top-up or `toOtherIdentity`) follow it, typed and Max alike.
    func testTheCoreTopUpSeamTakesTheBranchSendRead() async throws {
        balances.spendable = Self.amount * 10
        for isMax in [false, true] {
            for (identityId, own) in [(Self.identityA, true), (Self.identityB, false)] {
                let executor = makeExecutor()
                let prepared = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                XCTAssertEqual(prepared.paysCurrentIdentity, own, "max \(isMax)")
                _ = await confirmSend(executor, prepared)
                XCTAssertEqual(twoStep.runs.last?.paysCurrentIdentity, own, "max \(isMax) own \(own)")
            }
        }
        // Only Core to Identity carries the decision.
        _ = await confirmSend(makeExecutor(), try await prepare(makeExecutor(), .coreToPlatform))
        XCTAssertEqual(twoStep.runs.last?.paysCurrentIdentity, false)
    }

    /// Continue verifies Send's read against the live Current identity and refuses with nothing prepared
    /// (`identityUnverified`) when they disagree, either way: the Current identity named someone else's, or an
    /// identity named the Current one that is not it now.
    func testContinueRefusesACoreTopUpWhoseOwnerDisagreesWithTheLiveRead() async {
        await assertTopUpUnverified(of: Self.identityA, owner: .someoneElse)
        await assertTopUpUnverified(of: Self.identityB, owner: .spendingWallet(Self.walletId))
        currentIdentityId = nil
        await assertTopUpUnverified(of: Self.identityA, owner: .spendingWallet(Self.walletId))
        currentIdentityId = Self.identityA
    }

    /// Unknown never sends: while the identity context is not ready, or the snapshot is still loading and names no
    /// identity, whatever Send named, and when Send named the Current identity of another wallet or no owner at all.
    func testContinueRefusesACoreTopUpWhoseOwnerCannotBeConfirmed() async {
        identityContextReady = false
        await assertTopUpUnverified(of: Self.identityA, owner: .spendingWallet(Self.walletId))
        await assertTopUpUnverified(of: Self.identityB, owner: .someoneElse)
        identityContextReady = true
        identityLoading = true
        currentIdentityId = nil
        await assertTopUpUnverified(of: Self.identityA, owner: .spendingWallet(Self.walletId))
        await assertTopUpUnverified(of: Self.identityB, owner: .someoneElse)
        identityLoading = false
        currentIdentityId = Self.identityA
        await assertTopUpUnverified(of: Self.identityA, owner: .spendingWallet(Data([9])))
        await assertTopUpUnverified(of: Self.identityA, owner: .unknownToSite)
        await assertTopUpUnverified(of: Self.identityB, owner: .unknownToSite)
    }

    /// The identity context stopped being ready, or the snapshot is loading again with no identity named, after
    /// Continue: Confirm's Send
    /// refuses with the identity line (`identityUnverified`, Send's Try again) before the prompt, and after it as the
    /// last check before the seam; a Max too. Nothing runs.
    func testACoreTopUpWhoseIdentityContextStoppedBeingReadyIsNotSent() async throws {
        balances.spendable = Self.amount * 10
        for identityId in [Self.identityA, Self.identityB] {
            let executor = makeExecutor()
            for isMax in [false, true] {
                let before = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                identityContextReady = false
                await assertRefusedBeforeThePrompt(executor, before, "identityUnverified")
                XCTAssertTrue(loggedLines.last?.hasSuffix("cause=ownerUnverified") == true, "\(loggedLines)")
                identityContextReady = true

                let after = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                await assertAuthorized(executor, after)
                identityContextReady = false
                let outcome = await executor.send(after)
                XCTAssertTrue(isNotSent(outcome, "identityUnverified"), "\(outcome)")
                XCTAssertTrue(loggedLines.last?.hasSuffix("cause=ownerUnverified") == true, "\(loggedLines)")
                identityContextReady = true

                // Context ready, the snapshot loading and naming no identity: not known either.
                let loading = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                identityLoading = true
                currentIdentityId = nil
                await assertRefusedBeforeThePrompt(executor, loading, "identityUnverified")
                identityLoading = false
                currentIdentityId = Self.identityA
            }
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// The Current identity switched after Confirm's prompt: what Continue verified no longer holds, so the send is
    /// refused with the identity line, nothing runs; also before the prompt. Typed and Max, own and someone else's.
    func testACoreTopUpWhoseCurrentIdentitySwitchedIsNotSent() async throws {
        balances.spendable = Self.amount * 10
        for isMax in [false, true] {
            for identityId in [Self.identityA, Self.identityB] {
                currentIdentityId = Self.identityA
                let executor = makeExecutor()
                let prepared = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                await assertAuthorized(executor, prepared)
                currentIdentityId = Data(repeating: 0xC3, count: 32)
                let outcome = await executor.send(prepared)
                XCTAssertTrue(isNotSent(outcome, "identityUnverified"), "\(outcome)")
                XCTAssertTrue(loggedLines.last?.hasSuffix("cause=ownerUnverified") == true, "\(loggedLines)")

                currentIdentityId = Self.identityA
                let before = try await prepareTopUp(executor, of: identityId, isMax: isMax)
                currentIdentityId = nil
                await assertRefusedBeforeThePrompt(executor, before, "identityUnverified")
            }
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
        currentIdentityId = Self.identityA
    }

    /// The Current identity is unknown only while the network context is not ready or the snapshot is loading without
    /// an identity; no identity once loaded is known none, whether or not identity recovery settled (dashwallet-ios#1861).
    func testTheCurrentIdentityIsUnknownOnlyWhileTheContextOrTheSnapshotLoads() {
        let id = Data(repeating: 7, count: 32)
        XCTAssertEqual(DWCurrentUserIdentityInfo.knownCurrentIdentity(contextReady: false, isLoading: false, identityId: id),
                       .unknown)
        XCTAssertEqual(DWCurrentUserIdentityInfo.knownCurrentIdentity(contextReady: true, isLoading: true, identityId: nil),
                       .unknown)
        XCTAssertEqual(DWCurrentUserIdentityInfo.knownCurrentIdentity(contextReady: true, isLoading: false, identityId: nil),
                       KnownCurrentIdentity.none, "no identity while recovery has not settled is none")
        XCTAssertEqual(DWCurrentUserIdentityInfo.knownCurrentIdentity(contextReady: true, isLoading: true, identityId: id),
                       .identity(id))
    }

    /// With no Current identity known (recovery pending reads as none), a Core payment to someone else's identity goes.
    func testACoreTopUpOfSomeoneElsesIdentityGoesWithNoCurrentIdentity() async throws {
        currentIdentityId = nil
        defer { currentIdentityId = Self.identityA }
        balances.spendable = Self.amount * 10
        let executor = makeExecutor()
        let prepared = try await prepareTopUp(executor, of: Self.identityB)
        let outcome = await confirmSend(executor, prepared)
        guard case .sent = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(twoStep.runs.last?.paysCurrentIdentity, false)
    }

    private static let identityB = Data(repeating: 0xB2, count: 32)
    private static let walletId = Data([1])

    /// A Core top-up as Send hands it on: the Current identity is the spending wallet's own, any other someone else's.
    private func prepareTopUp(
        _ executor: ExternalSendExecutor, of identityId: Data, isMax: Bool = false
    ) async throws -> PreparedExternalSend {
        try await executor.prepare(
            route: .coreToIdentity,
            destination: Destination(type: .identityID, text: ScriptAddressCodec.base58Encode(identityId)),
            amount: isMax ? plannedLockMax() : Self.amount, isMax: isMax, sweepCredits: nil,
            destinationOwner: identityId == Self.identityA ? .spendingWallet(Self.walletId) : .someoneElse)
    }

    private func assertTopUpUnverified(
        of identityId: Data, owner: CreditSendDestinationOwner, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await makeExecutor().prepare(
                route: .coreToIdentity,
                destination: Destination(type: .identityID, text: ScriptAddressCodec.base58Encode(identityId)),
                amount: Self.amount, isMax: false, sweepCredits: nil, destinationOwner: owner)
            XCTFail("prepared for \(owner)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ExternalSendError, .identityUnverified, "\(owner)", file: file, line: line)
        }
        XCTAssertTrue(fees.calls.isEmpty, "nothing was priced", file: file, line: line)
    }

    /// A Core lock's Max goes only while it is still the very Max Send planned: one that grew (a new coin) or shrank
    /// since is a Max not confirmed, so Send plans it again, never sending the old amount.
    func testACoreLockMaxThatChangedSinceContinueIsAMaxNotConfirmed() async throws {
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            for change in [Int64(1_000), -1_000] {
                balances.spendable = Self.amount * 10
                let executor = makeExecutor()
                let planned = Self.amount * 10 - Self.twoStepFee - maxLockFee
                let max = try await prepare(executor, route, amount: planned, isMax: true)
                balances.spendable = UInt64(Int64(Self.amount * 10) + change)
                await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
                XCTAssertTrue(prompt.spendAmounts.isEmpty, "\(route) \(change)")
                XCTAssertTrue(twoStep.runs.isEmpty, "\(route) \(change)")
            }
        }
    }

    /// A Core lock's Max whose coins went over the input budget since Continue is a Max not confirmed before the
    /// prompt (Send plans it again and says why), never a refusal for its inputs after it.
    func testACoreLockMaxOverTheInputBudgetIsAMaxNotConfirmed() async throws {
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            balances.spendable = Self.amount * 10
            let executor = makeExecutor()
            let max = try await prepare(executor, route, isMax: true)
            maxLockAnswer = .tooManyInputs
            await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
            maxLockAnswer = nil
            XCTAssertTrue(twoStep.runs.isEmpty, "\(route)")
        }
    }

    /// A Max whose lock the input check refuses at Confirm's Send (the coins moved since Continue) is a Max not
    /// confirmed, never a plain failure; a typed amount keeps the failure.
    func testACoreLockMaxTheInputCheckRefusesIsAMaxNotConfirmed() async throws {
        let check = AssetLockInputLimit.Check(amountDuffs: Self.amount, inputBudget: 1)
        for route in [SendRoute.coreToIdentity, .coreToPlatform] {
            balances.spendable = Self.amount * 10
            let executor = makeExecutor()
            let max = try await prepare(executor, route, isMax: true)
            lockRefusals = [AssetLockInputLimit.TooManyInputsError(check: check)]
            await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
            XCTAssertTrue(loggedLines.last?.hasSuffix("cause=maxOverInputLimit") == true, "\(route) \(loggedLines)")
            XCTAssertTrue(twoStep.runs.isEmpty, "\(route)")
        }
        let executor = makeExecutor()
        let typed = try await prepare(executor, .coreToPlatform)
        lockRefusals = [AssetLockInputLimit.TooManyInputsError(check: check)]
        await assertRefusedBeforeThePrompt(executor, typed, "failed")
    }

    /// A minimum that stops Confirm's Send from passing a Max ends it as a Max not confirmed, so Send plans it again;
    /// a typed amount keeps its own refusal.
    func testAMaxThatTheMinimumStopsIsAMaxNotConfirmed() async throws {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        balances.spendable = Self.amount * 10
        let planned = Self.amount * 10 - Self.twoStepFee - maxLockFee
        let executor = makeExecutor()

        var max = try await prepare(executor, .coreToPlatform, amount: planned, isMax: true)
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=minimumOutputUnreadable") == true, "\(loggedLines)")

        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        max = try await prepare(executor, .coreToPlatform, amount: planned, isMax: true)
        ExternalSendFeeEstimator.minOutputCredits = { (planned + 1) * 1_000 }
        await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=maxBelowMinimum") == true, "\(loggedLines)")

        maxLockAnswer = .max(amountDuffs: 1, feeDuffs: maxLockFee)
        defer { maxLockAnswer = nil }
        max = try await prepare(executor, .coreToIdentity, amount: 1, isMax: true)
        await assertRefusedBeforeThePrompt(executor, max, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=maxBelowMinimum") == true, "\(loggedLines)")

        let typed = try await prepare(executor, .coreToIdentity, amount: 1)
        await assertRefusedBeforeThePrompt(executor, typed, "belowMinimum")
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// A lower miner fee does not hide a higher pool fee: the SDK builds up to the confirmed ceiling.
    func testAHigherPoolFeeUnderALowerMinerQuoteRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        fees.estimate = .fee(Self.twoStepFee, assetLockMinerFee: 500)
        lockFeeQuote = 500
        let prepared = try await prepare(executor, .coreToShielded)
        fees.estimate = .fee(Self.twoStepFee + 100, assetLockMinerFee: 500)
        lockFeeQuote = 300
        await assertRefusedBeforeThePrompt(executor, prepared, "failed")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(loggedLines)")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    func testAPlatformMaxWhoseFeeRoseRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        for route in [SendRoute.platformToCore, .platformToPlatform] {
            let prepared = try await prepare(executor, route, isMax: true)
            let higher = SendFundingCheck.withdrawal(.answer(
                Self.amount * 1000, canWithdraw: true, feeCredits: (prepared.fee + 1) * 1000))
            if route == .platformToCore { platformFunding.withdrawal = higher } else { platformFunding.transfer = higher }
            await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
            XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeRose") == true, "\(route): \(loggedLines)")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// A transfer Max goes only while the SDK still gives that very maximum for the recipient.
    func testAPlatformTransferMaxTheSDKNoLongerGivesIsAMaxNotConfirmed() async throws {
        let executor = makeExecutor()
        for maximum in [Self.amount + 1, Self.amount - 1, nil] as [UInt64?] {
            platformFunding.transferableMax = Self.amount
            let prepared = try await prepare(executor, .platformToPlatform, isMax: true)
            platformFunding.transferableMax = maximum
            await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
            XCTAssertTrue(loggedLines.last?.hasSuffix("cause=platformMaxNotConfirmed") == true, "\(loggedLines)")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// Whatever keeps Confirm's Send from checking a Max again ends it as a Max not confirmed, so Send plans it again.
    func testAMaxThatCannotBeCheckedAgainIsAMaxNotConfirmed() async throws {
        var executor = makeExecutor()
        balances.spendable = Self.amount * 10

        var prepared = try await prepare(executor, .coreToIdentity, isMax: true)
        fees.estimate = .unavailable
        await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeUnread") == true, "\(loggedLines)")

        fees.estimate = .fee(Self.twoStepFee, assetLockMinerFee: 500)
        prepared = try await prepare(executor, .coreToIdentity, isMax: true)
        // A Core lock's Max reads its coins through `maxLock`: coins that cannot be read are a fee that cannot be read.
        maxLockAnswer = .unreadable
        await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=feeUnread") == true, "\(loggedLines)")
        maxLockAnswer = nil

        prepared = try await prepare(executor, .platformToIdentity, isMax: true)
        balances.spendable = nil
        await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=fundsUnread") == true, "\(loggedLines)")

        // Only this case may run into the deadline.
        executor = makeExecutor(preflightDeadline: .milliseconds(50))
        balances.spendable = Self.amount * 10
        prepared = try await prepare(executor, .platformToShielded, isMax: true)
        var held: CheckedContinuation<Void, Never>?
        credits.refusalSuspension = { await withCheckedContinuation { held = $0 } }
        await assertRefusedBeforeThePrompt(executor, prepared, "balanceChanged")
        XCTAssertTrue(loggedLines.last?.hasSuffix("cause=preflightTimedOut") == true, "\(loggedLines)")
        held?.resume()
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
    }

    /// The seam judges Platform to Shielded's capacity at Confirm; the funding step does not read it a second time.
    func testConfirmLeavesPlatformToShieldedCapacityToTheSeam() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToShielded)
        platformFunding.capacity = nil
        await assertAuthorized(executor, prepared)
    }

    /// The minimum refusal's line, written before the prompt, names the refusal.
    func testTheOutcomeLineOfAMinimumRefusalIsWrittenBeforeThePrompt() async throws {
        let line = try await sendLine(makeExecutor(), .coreToIdentity, amount: 1)
        XCTAssertEqual(
            line,
            "External send outcome: notSent(belowMinimum) route=coreToIdentity max=false cause=MinimumAmountRefusal")
        XCTAssertTrue(prompt.spendAmounts.isEmpty, "no PIN for an amount below the minimum")
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// Reads that do not answer within the deadline refuse the send before the prompt, as not sent.
    func testChecksThatDoNotAnswerInTimeRefuseBeforeThePrompt() async throws {
        let executor = makeExecutor(preflightDeadline: .milliseconds(50))
        let prepared = try await prepare(executor, .platformToShielded)
        var held: CheckedContinuation<Void, Never>?
        credits.refusalSuspension = { await withCheckedContinuation { held = $0 } }

        await assertRefusedBeforeThePrompt(executor, prepared, "failed")

        XCTAssertEqual(loggedLines.last,
                       "External send outcome: notSent(failed) route=platformToShielded max=false cause=preflightTimedOut")
        held?.resume()
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// Every check runs again after the prompt: a refusal that appears while the prompt is up is the send's outcome,
    /// with one line, and no seam runs.
    func testTheChecksRunAgainAfterThePromptWithOneLine() async throws {
        let executor = makeExecutor()
        balances.spendable = Self.amount * 10
        let cases: [(SendRoute, Bool, () -> Void, String)] = [
            (.platformToShielded, false, {
                self.credits.refusalsBeforeSend = [nil, CoordinatorError.platformShieldCapacityChanged(maxShieldableCredits: 1)]
            }, "failed"),
            (.coreToShielded, true, {
                self.twoStep.refusalsBeforeSend = [nil, CoordinatorError.drainBalanceChanged]
            }, "balanceChanged"),
            (.coreToIdentity, false, {
                // The gate runs before and after the reads, before the prompt; the third call is the send's.
                self.lockRefusals = [nil, nil, self.walletSendError(self.offlineCode)]
            }, "offline"),
        ]
        for (route, isMax, script, reason) in cases {
            let prepared = try await prepare(executor, route, isMax: isMax)
            script()
            let lines = loggedLines.count
            let asked = prompt.spendAmounts.count
            await assertAuthorized(executor, prepared)
            XCTAssertEqual(prompt.spendAmounts.count, asked + 1, "\(route): the checks passed, the PIN was asked")
            let outcome = await executor.send(prepared)
            XCTAssertTrue(isNotSent(outcome, reason), "\(route): \(outcome)")
            XCTAssertEqual(loggedLines.count, lines + 1, "\(route): one outcome line")
        }
        XCTAssertTrue(twoStep.runs.isEmpty)
        XCTAssertTrue(credits.runs.isEmpty)
    }

    /// A send discarded (Cancel, a close of the flow) while a check's read is suspended ends abandoned: no prompt,
    /// no outcome line.
    func testASendDiscardedWhileTheChecksRunIsAbandonedWithoutAPrompt() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToShielded)
        var held: CheckedContinuation<Void, Never>?
        twoStep.refusalSuspension = { await withCheckedContinuation { held = $0 } }
        var promptOpened = false

        let checks = Task { await executor.authorize(prepared, promptOpens: { promptOpened = true }) }
        while held == nil { await Task.yield() }
        executor.discard(prepared)
        held?.resume()
        let authorization = await checks.value

        guard case .abandoned = authorization else { return XCTFail("\(authorization)") }
        XCTAssertFalse(promptOpened)
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertTrue(loggedLines.isEmpty, "nobody waits for an outcome")
        XCTAssertTrue(twoStep.runs.isEmpty)
    }

    /// The wallet switched while a check's read is suspended: refused before the prompt, with one line.
    func testAWalletSwitchWhileTheChecksRunRefusesBeforeThePrompt() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToShielded)
        var held: CheckedContinuation<Void, Never>?
        credits.refusalSuspension = { await withCheckedContinuation { held = $0 } }

        let checks = Task { await executor.authorize(prepared) }
        while held == nil { await Task.yield() }
        context = ExternalSendContext(walletId: Data([2]), network: .testnet)
        held?.resume()
        let authorization = await checks.value

        guard case .refused(let outcome) = authorization else { return XCTFail("\(authorization)") }
        XCTAssertTrue(isNotSent(outcome, "failed"), "\(outcome)")
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertEqual(loggedLines, [
            "External send outcome: notSent(failed) route=platformToShielded max=false cause=contextChanged"
        ])
    }

    /// The prompt opens only once every check passed, and `authorize` says so before it asks.
    func testThePromptOpensAfterTheChecks() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .platformToShielded)
        var checksAtOpen = -1
        let authorization = await executor.authorize(prepared, promptOpens: { [unowned self] in
            checksAtOpen = credits.refusalChecks
            XCTAssertTrue(prompt.spendAmounts.isEmpty, "the prompt is not up yet")
        })
        guard case .authorized = authorization else { return XCTFail("\(authorization)") }
        XCTAssertEqual(checksAtOpen, 1)
        XCTAssertEqual(prompt.spendAmounts.count, 1)
    }

    /// A seam's refusal keeps the class its error reads as: a drain read that may have left is in flight, not coerced
    /// to failed.
    func testARefusalBeforeThePromptKeepsItsClass() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .coreToShielded, isMax: true)
        let maybeSent = PlatformWalletError.walletOperation(
            Self.rawText, payment: PlatformPaymentClass(delivery: .maybeSent, isRetryable: false))
        twoStep.refusalsBeforeSend = [LiveCoreTwoStepSend.drainFailure(maybeSent)]

        let authorization = await executor.authorize(prepared)

        guard case .refused(let outcome) = authorization, case .inFlight = outcome else {
            return XCTFail("\(authorization)")
        }
        XCTAssertTrue(prompt.spendAmounts.isEmpty)
        XCTAssertEqual(loggedLines.count, 1)
        XCTAssertFalse(loggedLines[0].contains(Self.rawText))
    }

    /// The Core → Shielded Max drain: Confirm's Send and the send read the same confirmation reader, with the same
    /// figures, and read its failure the same way.
    func testTheDrainSeamChecksAndRunsWithTheSameReader() async throws {
        var reads: [[UInt64]] = []
        let live = LiveCoreTwoStepSend(makeCoordinator: { ShieldedTransferCoordinator() }, confirmDrain: {
            reads.append([$0, $1])
            throw CoordinatorError.drainBalanceChanged
        })
        let recipient = Destination(
            type: .shieldedAddress, text: try shieldedText(mainnet: WalletEnvironment.isMainnet))

        let refusal = await live.refusalBeforeSend(
            route: .coreToShielded, destination: recipient, amount: Self.amount, bindingFeeDuffs: 7,
            lockMinerFeeDuffs: 0, isMax: true)
        let result = await live.run(
            route: .coreToShielded, destination: recipient, amount: Self.amount, bindingFeeDuffs: 7,
            lockMinerFeeDuffs: 0, isMax: true, paysCurrentIdentity: false)

        XCTAssertEqual(reads, [[Self.amount, 7], [Self.amount, 7]])
        let checked = try XCTUnwrap(refusal)
        guard case .failed(let error, false) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(SendDecision.errorName(checked), SendDecision.errorName(error))
        XCTAssertTrue(isNotSent(SendOutcome(error: checked), "balanceChanged"))

        let typed = await live.refusalBeforeSend(
            route: .coreToShielded, destination: recipient, amount: Self.amount, bindingFeeDuffs: 7,
            lockMinerFeeDuffs: 0, isMax: false)
        XCTAssertNil(typed)
        XCTAssertEqual(reads.count, 2, "a typed amount has no drain to confirm")
    }

    /// The asset-lock routes' own check refuses while a removal reloads the wallet, as the send's funding call does,
    /// and holds nothing.
    func testTheAssetLockCheckRefusesWhileAWalletReloads() {
        let registry = ShieldedAssetLocksInFlight.shared
        guard registry.beginRemoval() == .admitted else {
            return XCTFail("the shared registry has activity left over")
        }
        let refusal = LiveCoreTwoStepSend.lockRefusal(
            route: .coreToIdentity, amount: Self.amount, platformFeeDuffs: Self.twoStepFee, isMax: false)
        registry.endRemoval()

        guard case .walletReloading? = refusal as? CoordinatorError else { return XCTFail("\(String(describing: refusal))") }
        XCTAssertFalse(registry.hasActivity)
        XCTAssertEqual(
            LiveCoreTwoStepSend.lockInputCheck(
                route: .coreToIdentity, amount: Self.amount, platformFeeDuffs: Self.twoStepFee, isMax: false),
            LiveCoreTwoStepSend.identityTopUpInputCheck(lockDuffs: Self.amount + Self.twoStepFee),
            "the check the top-up itself makes")
        XCTAssertNil(LiveCoreTwoStepSend.lockInputCheck(
            route: .coreToShielded, amount: Self.amount, platformFeeDuffs: 0, isMax: true), "the drain's lock is the SDK's")
    }

    /// The credit seam asks Platform to Shielded's capacity reader for the credits it shields, and reads a capacity
    /// refusal as the send reads it: not sent, a Max not confirmed on a Max. The other credit routes read nothing.
    func testTheCreditSeamRoutesItsChecksToTheSendsReaders() async throws {
        var capacityReads: [UInt64] = []
        var feeLimits: Set<UInt64> = []
        var sweepReads = 0
        let live = LiveShieldedPlatformSend(
            sweepRefusal: { _, _ in sweepReads += 1; return nil },
            shieldCapacityRefusal: { amountCredits, maxFeeCredits in
                capacityReads.append(amountCredits)
                feeLimits.insert(maxFeeCredits)
                return CoordinatorError.platformShieldCapacityChanged(maxShieldableCredits: 1)
            })
        let recipient = Destination(
            type: .shieldedAddress, text: try shieldedText(mainnet: WalletEnvironment.isMainnet))

        for (isMax, reason) in [(false, "failed"), (true, "balanceChanged")] {
            let refusal = await live.refusalBeforeSend(
                route: .platformToShielded, destination: recipient, amount: Self.amount, bindingFeeDuffs: 1,
                isMax: isMax, shieldedPlan: nil)
            let error = try XCTUnwrap(refusal, "isMax \(isMax)")
            XCTAssertTrue(isNotSent(SendOutcome(error: error), reason), "isMax \(isMax): \(error)")
        }
        XCTAssertEqual(capacityReads, [Self.amount * 1000, Self.amount * 1000])
        XCTAssertEqual(feeLimits, [1000], "the shield is held to the fee Confirm showed")
        let unlimited = await live.refusalBeforeSend(
            route: .platformToShielded, destination: recipient, amount: Self.amount, bindingFeeDuffs: 0,
            isMax: false, shieldedPlan: nil)
        guard case .platformFeeUnavailable? = unlimited as? CoordinatorError else {
            return XCTFail("a shield without a shown fee is refused: \(String(describing: unlimited))")
        }

        for route in [SendRoute.platformToCore, .platformToPlatform, .shieldedToPlatform] {
            let refusal = await live.refusalBeforeSend(
                route: route, destination: destination(for: route), amount: Self.amount, bindingFeeDuffs: 1,
                isMax: false, shieldedPlan: nil)
            XCTAssertNil(refusal, "\(route)")
        }
        XCTAssertEqual(capacityReads.count, 2)
        XCTAssertEqual(sweepReads, 0, "only a Max with an SDK plan re-plans its sweep")
    }

    // MARK: - Outcome log line: every site names the route and the deciding error

    private static let rawText = "RAW-PLATFORM-TEXT-91c2"

    private func sendLine(_ executor: ExternalSendExecutor, _ route: SendRoute, isMax: Bool = false,
                          amount: UInt64 = amount) async throws -> String {
        let countBefore = loggedLines.count
        _ = await confirmSend(executor, try await prepare(executor, route, amount: amount, isMax: isMax))
        XCTAssertEqual(loggedLines.count, countBefore + 1, "one outcome line per send: \(route)")
        return loggedLines.last ?? ""
    }

    func testTheOutcomeLineOfACoreBroadcastFailureNamesTheRouteAndTheError() async throws {
        standard.broadcastOutcome = .rejected(txid: "t", reason: Self.rawText)
        let line = try await sendLine(makeExecutor(), .coreToCore)
        XCTAssertTrue(
            line.hasPrefix("External send outcome: notSent(rejected) route=coreToCore max=false cause=NSError("), line)
        XCTAssertFalse(line.contains(Self.rawText), line)
    }

    func testTheOutcomeLineOfAPaymentRequestFailureNamesTheError() async throws {
        paymentRequest.sendError = BIP70Error.expired
        let executor = makeExecutor()
        _ = await confirmSend(executor, try await prepareRequest(executor, amount: verifiedRequest.confirmation.amount))
        XCTAssertEqual(
            loggedLines.last,
            "External send outcome: notSent(expired) route=coreToCore max=false cause=BIP70Error.expired")
    }

    func testTheOutcomeLineOfAMinimumRefusalNamesTheRefusal() async throws {
        let line = try await sendLine(makeExecutor(), .coreToIdentity, amount: 1)
        XCTAssertEqual(
            line,
            "External send outcome: notSent(belowMinimum) route=coreToIdentity max=false cause=MinimumAmountRefusal")
    }

    func testTheOutcomeLinesOfTheTwoStepRoutesNameTheErrorAndWhatOverrodeIt() async throws {
        var line: String
        let executor = makeExecutor()
        let error = CoordinatorError.transferFailed(PlatformWalletError.walletOperation(Self.rawText))
        let errorName =
            "ShieldedTransferCoordinator.CoordinatorError.transferFailed(PlatformWalletError.walletOperation)"

        twoStep.result = .failed(error, assetLockRecorded: false)
        line = try await sendLine(executor, .coreToShielded)
        XCTAssertEqual(
            line,
            "External send outcome: inFlight route=coreToShielded max=false cause=\(errorName)")

        twoStep.result = .failed(CoordinatorError.noWallet, assetLockRecorded: true)
        line = try await sendLine(executor, .coreToIdentity)
        XCTAssertEqual(
            line,
            "External send outcome: inFlight route=coreToIdentity max=false "
                + "cause=ShieldedTransferCoordinator.CoordinatorError.noWallet after=assetLockRecorded")

        twoStep.result = .lockHeld(Self.heldLock, after: error)
        line = try await sendLine(executor, .coreToShielded)
        XCTAssertEqual(
            line,
            "External send outcome: lockHeld(type=5) route=coreToShielded max=false cause=\(errorName) after=lockHeld")

        twoStep.result = .unconfirmed
        line = try await sendLine(executor, .coreToShielded)
        XCTAssertEqual(
            line,
            "External send outcome: inFlight route=coreToShielded max=false cause=unconfirmed")
        XCTAssertFalse(loggedLines.contains { $0.contains(Self.rawText) })
    }

    /// The Shielded to Core withdrawal of 2026-11-24: an untyped SDK error before any broadcast stays `inFlight`, and
    /// the line says which error decided it.
    func testTheOutcomeLinesOfTheCreditRoutesNameTheErrorAndTheHandOver() async throws {
        var line: String
        let executor = makeExecutor()
        let error = PlatformWalletError.walletOperation(Self.rawText)
        for route in creditRoutes {
            credits.result = .failed(error, handedOver: false)
            identityTopUp.result = .failed(error, handedOver: false)
            line = try await sendLine(executor, route)
            XCTAssertEqual(
                line,
                "External send outcome: inFlight route=\(route) max=false cause=PlatformWalletError.walletOperation")

            credits.result = .failed(CoordinatorError.authCancelled, handedOver: true)
            identityTopUp.result = .failed(CoordinatorError.authCancelled, handedOver: true)
            line = try await sendLine(executor, route)
            XCTAssertEqual(
                line,
                "External send outcome: inFlight route=\(route) max=false "
                    + "cause=ShieldedTransferCoordinator.CoordinatorError.authCancelled after=handedOver")

            credits.result = .notStarted
            identityTopUp.result = .notStarted
            line = try await sendLine(executor, route)
            XCTAssertEqual(
                line,
                "External send outcome: notSent(failed) route=\(route) max=false cause=notStarted")
        }
        scriptIdentity()
        for route in identityRoutes {
            identityCredits.result = .failed(error, handedOver: false)
            line = try await sendLine(executor, route, amount: Self.identityAmount)
            XCTAssertEqual(
                line,
                "External send outcome: inFlight route=\(route) max=false cause=PlatformWalletError.walletOperation")
        }
        XCTAssertFalse(loggedLines.contains { $0.contains(Self.rawText) })
    }

    /// A second Send of the same plan is refused in flight and writes no line of its own: the send that took the plan
    /// writes the one line, with what really happened.
    func testASecondSendOfTheSamePlanWritesNoSecondOutcomeLine() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare(executor, .shieldedToCore)
        _ = await confirmSend(executor, prepared)
        let second = await confirmSend(executor, prepared)
        XCTAssertTrue(isInFlight(second), "\(second)")
        XCTAssertEqual(loggedLines, ["External send outcome: sent route=shieldedToCore max=false"])
    }
}

extension BIP70ConfirmationBox {
    /// A verified payment request paying `amount` to `address`, as the BIP70 fetch hands it over.
    static func fixture(address: String, amount: UInt64, merchantName: String? = "Merchant",
                        memo: String? = "Order 7", isSecure: Bool = false,
                        callbackScheme: String? = nil, expires: UInt64 = 0) -> BIP70ConfirmationBox {
        let details = PaymentDetails(network: "test", outputs: [], expires: expires, memo: memo)
        return BIP70ConfirmationBox(Confirmation(
            merchantName: merchantName, isSecure: isSecure, recipients: [(address: address, amount: amount)],
            amount: amount, estimatedFee: 226, network: .testnet, paymentURL: nil, scheme: "dash",
            merchantData: nil, memo: memo, callbackScheme: callbackScheme,
            request: PaymentRequest(serializedDetails: details.encoded())))
    }
}

/// The identity top-up from Platform credits takes the SDK's top-up for any identity, for the holder's Current identity
/// and for someone else's alike (dashpay/platform#5929).
extension ExternalSendExecutorTests {
    private struct TopUpCall: Equatable {
        let identityId: Data
        let amountDuffs: UInt64
    }

    private final class TopUpCalls {
        var calls: [TopUpCall] = []
    }

    private static let ownIdentityId = Data(repeating: 0x11, count: 32)
    private static let otherIdentityId = Data(repeating: 0x22, count: 32)

    private func makeTopUp(_ recorder: TopUpCalls, error: Error? = nil) -> LiveIdentityTopUpFromCredits {
        LiveIdentityTopUpFromCredits(
            topUp: { identityId, amountDuffs, _ in
                recorder.calls.append(TopUpCall(identityId: identityId, amountDuffs: amountDuffs))
                if let error { throw error }
            })
    }

    private func run(_ topUp: LiveIdentityTopUpFromCredits, to identityId: Data) async -> CreditsSendResult {
        await topUp.run(route: .platformToIdentity,
                        destination: Destination(type: .identityID, text: identityId.toBase58String()),
                        amount: 50_000, bindingFeeDuffs: 100, destinationOwner: .unknownToSite)
    }

    /// The route hands every identity, the holder's own too, to the top-up seam. Which SDK call the top-up makes is
    /// pinned by `scripts/test_identity_top_up_compatibility.py`, whose fake wallet offers only the top-up for any
    /// identity (`topUpIdentityFromAddresses`), so `fromPlatform` compiles against nothing else.
    func testEveryIdentityIsHandedToTheTopUp() async {
        for identityId in [Self.ownIdentityId, Self.otherIdentityId] {
            let recorder = TopUpCalls()
            let result = await run(makeTopUp(recorder), to: identityId)

            XCTAssertEqual(recorder.calls, [TopUpCall(identityId: identityId, amountDuffs: 50_000)])
            guard case .completed = result else { return XCTFail("\(result)") }
        }
    }

    /// The SDK's `WalletRemovedBeforeSend` (FFI 98, classed not sent by Rust) comes before the broadcast, even when
    /// signing already ran: nothing was sent, and the send starts over. A 98 without a class proves nothing.
    func testAWalletRemovedBeforeTheBroadcastIsNotStarted() async {
        let removed = PlatformWalletError.notFound(
            "removed", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        let result = await run(makeTopUp(TopUpCalls(), error: removed), to: Self.otherIdentityId)
        guard case .notStarted = result else { return XCTFail("\(result)") }

        let unclassified = await run(makeTopUp(TopUpCalls(), error: PlatformWalletError.notFound("removed")),
                                     to: Self.otherIdentityId)
        guard case .failed(let error, false) = unclassified, case .inFlight = SendOutcome(error: error) else {
            return XCTFail("\(unclassified)")
        }
    }

    /// A 98 the wallet classes maybe sent is never taken for a wallet removed before the broadcast: the outcome decides.
    func testANotFoundTheWalletClassesMaybeSentIsLeftToTheOutcome() async {
        let result = await run(makeTopUp(TopUpCalls(), error: PlatformWalletError.notFound("x", payment: .maybeSent)),
                               to: Self.otherIdentityId)

        guard case .failed(_, let handedOver) = result else { return XCTFail("\(result)") }
        XCTAssertFalse(handedOver)
    }

    /// Platform does not know the identity, and Rust classes the refusal not sent: not sent, identity not found.
    func testIdentityPlatformDoesNotKnowIsNotSentAsNotFound() async {
        let topUp = makeTopUp(TopUpCalls(), error: PlatformWalletError.identityNotFound(
            "gone", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)))
        let result = await run(topUp, to: Self.otherIdentityId)

        guard case .failed(let error, let handedOver) = result else { return XCTFail("\(result)") }
        XCTAssertFalse(handedOver)
        guard case .notSent(.identityNotFound) = SendOutcome(error: error) else {
            return XCTFail("\(SendOutcome(error: error))")
        }
    }
}

/// The payment request is built and signed without a prompt (Confirm's Send asks, `ExternalSendExecutor.authorize`,
/// ADR-0093); the send's own refusals that need no PIN refuse it while preparing and again before Confirm's prompt.
@MainActor
final class LiveCorePaymentRequestSendTests: XCTestCase {
    /// The send holds the one send slot the host app shares: a runtime stop it runs at launch keeps the slot closed
    /// for a while (as `SendInFlightTests` waits for it). Wait for it, with a bound.
    override func setUp() async throws {
        try await super.setUp()
        let deadline = Date().addingTimeInterval(60)
        while SendInFlight.currentRefusal != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(SendInFlight.currentRefusal, "the host app kept the send slot closed")
    }

    override func tearDown() async throws {
        // A failed test must not leave the slot held for the next one.
        if SendInFlight.isActive { SendInFlight.end() }
        try await super.tearDown()
    }

    private final class Wallet: WalletSending {
        var fee: UInt64 = 1_234
        var builds = 0
        var broadcasts = 0
        func buildSignedTransaction(recipients: [(address: String, amountDuffs: UInt64)]) async throws -> PreparedSend {
            builds += 1
            return PreparedSend(txData: Data([1]), fee: fee, txHashDisplay: Data(repeating: 2, count: 32))
        }
        func broadcast(_ prepared: PreparedSend) async throws -> String {
            broadcasts += 1
            return "00"
        }
        var signerError: Error?
        func refuseIfSignerChanged(_ prepared: PreparedSend) throws {
            if let signerError { throw signerError }
        }
    }

    private struct NoReceive: ReceiveAddressProviding { func receiveAddress() -> String? { nil } }
    private struct NoAuth: SendAuthorizing { func authorize(spendAmount: UInt64) async throws {} }
    private let address = "yRpspK93iBf5kASFGCnmkJ1VFGo2tCdFSW"

    private func send(_ wallet: Wallet, clock: @escaping () -> Date = Date.init) -> LiveCorePaymentRequestSend {
        LiveCorePaymentRequestSend(
            makeService: {
                BIP70PaymentService(wallet: wallet, receiveAddress: NoReceive(), auth: NoAuth(), clock: clock)
            })
    }

    /// A request that expired while Confirm stayed open is refused by Confirm's Send before its prompt.
    func testARequestExpiredWhileConfirmWasOpenRefusesBeforeThePrompt() async throws {
        let wallet = Wallet()
        let expires: UInt64 = 1_900_000_000
        var now = Date(timeIntervalSince1970: TimeInterval(expires - 60))
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000, expires: expires)
        let prepared = try await send(wallet, clock: { now }).preparePaymentRequestSend(request)
        try prepared.checkSendable()

        now = Date(timeIntervalSince1970: TimeInterval(expires + 60))
        do {
            try prepared.checkSendable()
            XCTFail("an expired request was offered")
        } catch BIP70Error.expired {}
        XCTAssertEqual(wallet.broadcasts, 0)
    }

    func testPreparingBuildsWithTheBuiltFeeAndNeitherPostsNorBroadcasts() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)

        let prepared = try await send(wallet).preparePaymentRequestSend(request)

        XCTAssertEqual(prepared.fee, 1_234, "Confirm shows, and its prompt covers, the built fee")
        XCTAssertEqual(wallet.builds, 1)
        XCTAssertEqual(wallet.broadcasts, 0)
    }

    /// Confirm's Send runs the request's own refusals before its prompt: another send in the one send slot refuses.
    func testThePreparedSendRefusesBeforeThePromptWhileAnotherSendHoldsTheSlot() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        let prepared = try await send(wallet).preparePaymentRequestSend(request)

        try SendInFlight.begin()
        do {
            try prepared.checkSendable()
            XCTFail("a send was offered while another held the slot")
        } catch {
            XCTAssertTrue(SendInFlight.isRefusal(error as NSError), "\(error)")
        }
        SendInFlight.end()
        XCTAssertEqual(wallet.broadcasts, 0)
    }

    /// The built fee Confirm showed and the PIN covered is the fee the send is held to: a build above the request's
    /// one-input preview goes out, once (develop's #1579 check compares with the approved fee, not the preview).
    func testABuiltFeeAboveThePreviewIsTheApprovedFeeAndSends() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        XCTAssertLessThan(request.confirmation.estimatedFee, 1_234, "precondition: the build costs more than the preview")

        let prepared = try await send(wallet).preparePaymentRequestSend(request)
        _ = try await prepared.send()

        XCTAssertEqual(wallet.broadcasts, 1)
    }

    /// A second preparation of a request another one holds is refused by the request's claim, and releases nothing:
    /// the first send keeps its claim, so no third preparation can build and pay the request again.
    func testARefusedClaimReleasesNoOtherSendsClaim() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        _ = try await send(wallet).preparePaymentRequestSend(request)
        for _ in 0..<2 {
            do {
                _ = try await send(wallet).preparePaymentRequestSend(request)
                XCTFail("a second preparation took the held request")
            } catch BIP70Error.alreadySent {}
        }
        XCTAssertEqual(wallet.builds, 1, "only the first preparation built")
    }

    /// The send runs holding the one send slot: while another send holds it, nothing is POSTed or broadcast, the
    /// refusal is the slot's (not sent), and the request is given back.
    func testTheSendHoldsTheOneSendSlot() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        let prepared = try await send(wallet).preparePaymentRequestSend(request)

        try SendInFlight.begin()
        do {
            _ = try await prepared.send()
            XCTFail("a send ran while another held the slot")
        } catch {
            XCTAssertTrue(SendInFlight.isRefusal(error as NSError), "\(error)")
        }
        SendInFlight.end()
        XCTAssertEqual(wallet.broadcasts, 0)

        // The refusal gave the request back: Retry builds it again and sends.
        let again = try await send(wallet).preparePaymentRequestSend(request)
        _ = try await again.send()
        XCTAssertEqual(wallet.builds, 2)
        XCTAssertEqual(wallet.broadcasts, 1)
        XCTAssertFalse(SendInFlight.isActive, "the slot is released once the send returns")
    }

    /// Another send in the one send slot refuses the preparation, and gives the request back.
    func testASendInTheSlotRefusesThePreparationAndReleasesTheRequest() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)

        try SendInFlight.begin()
        do {
            _ = try await send(wallet).preparePaymentRequestSend(request)
            XCTFail("a preparation went on while another send held the slot")
        } catch {
            XCTAssertTrue(SendInFlight.isRefusal(error as NSError), "\(error)")
        }
        SendInFlight.end()

        _ = try await send(wallet).preparePaymentRequestSend(request)
        XCTAssertEqual(wallet.builds, 2, "the refused attempt released the request")
    }

    /// A request built by another wallet or network than the active one is refused before Confirm shows it, and given
    /// back.
    func testAChangedSignerRefusesThePreparationAndReleasesTheRequest() async throws {
        let wallet = Wallet()
        wallet.signerError = SwiftDashSDKTransactionSender.SendError.signerChanged
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        do {
            _ = try await send(wallet).preparePaymentRequestSend(request)
            XCTFail("a stale build went on")
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {}
        XCTAssertFalse(request.confirmation.sendGuard.isClaimed, "the request is given back")
        XCTAssertEqual(wallet.broadcasts, 0)
    }

    /// The wallet or network changing while Confirm is open refuses Confirm's Send before its prompt.
    func testAChangedSignerRefusesBeforeConfirmsPrompt() async throws {
        let wallet = Wallet()
        let request = BIP70ConfirmationBox.fixture(address: address, amount: 100_000)
        let prepared = try await send(wallet).preparePaymentRequestSend(request)

        wallet.signerError = SwiftDashSDKTransactionSender.SendError.signerChanged
        do {
            try prepared.checkSendable()
            XCTFail("a stale build was offered")
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {}
        XCTAssertEqual(wallet.broadcasts, 0)
    }
}

extension PlatformWithdrawalAmountCheck {
    /// An SDK answer about `amountCredits`, with the fee it reserves when accepted.
    static func answer(_ amountCredits: UInt64, canWithdraw: Bool, feeCredits: UInt64 = 3_000_000,
                       reason: String? = nil, minCredits: UInt64? = nil, maxCredits: UInt64? = nil) -> Self {
        PlatformWithdrawalAmountCheck(
            amountCredits: amountCredits, canWithdraw: canWithdraw, estimatedFeeCredits: canWithdraw ? feeCredits : 0,
            reason: canWithdraw ? nil : reason, minWithdrawableCredits: minCredits, maxWithdrawableCredits: maxCredits)
    }
}

/// The executor's tests prepare sends whose owner History's row does not read. An identity is someone else's, as Send
/// reads one that is not the Current identity (a Core top-up's owner must be named).
extension ExternalSendExecutor {
    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?
    ) async throws -> PreparedExternalSend {
        try await prepare(
            route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits,
            destinationOwner: destination.type == .identityID ? .someoneElse : .unknownToSite)
    }
}

/// The new Send's standard Core send builds and signs without a prompt (Confirm's Send asks,
/// `ExternalSendExecutor.authorize`, ADR-0093); the send's own refusals that need no PIN refuse it while preparing.
@MainActor
final class LiveCoreStandardSendTests: XCTestCase {
    /// `checkSendable` reads the one send slot the host app shares, which a launch-time runtime stop keeps closed for a
    /// while (as `SendInFlightTests` waits for it). Wait for it, with a bound.
    override func setUp() async throws {
        try await super.setUp()
        let deadline = Date().addingTimeInterval(60)
        while SendInFlight.currentRefusal != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(SendInFlight.currentRefusal, "the host app kept the send slot closed")
    }

    private var broadcasts = 0

    func testPreparingReturnsTheBuiltSendAndBroadcastsNothing() async throws {
        let live = LiveCoreStandardSend(prepare: { address, amount in
            PreparedStandardSend(
                txData: Data([0x01]), txHash: Data(repeating: 0xa1, count: 32), fee: 226, address: address,
                amount: amount, ensureOnlineAction: {},
                broadcastAction: { [unowned self] in
                    broadcasts += 1
                    return .accepted(txid: String(repeating: "a1", count: 32))
                })
        })

        let send = try await live.prepareStandardSend(address: "yRpspK93iBf5kASFGCnmkJ1VFGo2tCdFSW", amount: 100_000)

        XCTAssertEqual(send.debit, 100_226, "the figure Confirm's prompt is given")
        XCTAssertEqual(broadcasts, 0, "nothing is broadcast before Confirm's Send")
    }

    /// A refusal that needs no PIN (another send in the slot, offline, another wallet active) refuses the preparation.
    func testARefusalThatNeedsNoPINRefusesThePreparation() async throws {
        struct Busy: Error {}
        let live = LiveCoreStandardSend(prepare: { address, amount in
            PreparedStandardSend(
                txData: Data([0x01]), txHash: Data(repeating: 0xa1, count: 32), fee: 226, address: address,
                amount: amount, checkSendableAction: { throw Busy() },
                broadcastAction: { .accepted(txid: String(repeating: "a1", count: 32)) })
        })

        do {
            _ = try await live.prepareStandardSend(address: "yRpspK93iBf5kASFGCnmkJ1VFGo2tCdFSW", amount: 100_000)
            XCTFail("a refused send went on")
        } catch is Busy {}
    }
}
