//
//  BroadcastSignerTests.swift
//  DashWalletTests
//
//  Every Core transaction the app built and signed is refused before it is submitted, or before
//  its bytes go to a merchant, once another wallet or network is active (dashwallet-ios#1624).
//  A `ManagedPlatformWallet` cannot be built outside the SDK, so the signers here answer the
//  live check through the `SendSigner` test seam.
//

import XCTest
import SwiftDashSDK
@testable import dashpay

@MainActor
private final class ActiveContext {
    /// What the live check answers: nil while the signer is still the active wallet and network.
    var mismatch: String?

    func signer() -> SwiftDashSDKTransactionSender.SendSigner {
        SwiftDashSDKTransactionSender.SendSigner(
            walletId: Data(repeating: 0x5a, count: 32), network: .testnet) { [unowned self] in mismatch }
    }
}

@MainActor
final class BroadcastSignerTests: XCTestCase {

    private func accepted() -> CoreTransactionBroadcastOutcome {
        .accepted(txid: String(repeating: "ab", count: 32))
    }

    // MARK: broadcast(_:signedBy:) — the check and the submit as one step

    func testSubmitCheckedRefusesASwitchedSignerWithoutSubmitting() throws {
        let context = ActiveContext()
        let signer = context.signer()
        var submitted = 0

        context.mismatch = "wallet changed"
        XCTAssertThrowsError(try SwiftDashSDKTransactionSender.submitChecked(signedBy: signer) {
            submitted += 1
        }) { error in
            guard case SwiftDashSDKTransactionSender.SendError.signerChanged = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertEqual(submitted, 0)

        context.mismatch = nil
        try SwiftDashSDKTransactionSender.submitChecked(signedBy: signer) { submitted += 1 }
        XCTAssertEqual(submitted, 1)
    }

    // MARK: BIP70 adapter

    /// A prepared send whose submit runs the check and the submit as `broadcast(_:signedBy:)`
    /// does. `SignedTransaction.init(tx:signer:)` itself needs a `FinalizedCoreTransaction`,
    /// which tests cannot build; the non-optional `signedBy:` is what binds it to its signer.
    private func preparedSend(
        _ context: ActiveContext, onSubmit: @escaping () -> Void
    ) -> PreparedSend {
        let signer = context.signer()
        let outcome = accepted()
        let signed = SwiftDashSDKWalletSending.SignedTransaction(signer: signer) {
            // The adapter calls this off the main actor; `broadcast(_:signedBy:)` hops to it.
            var result: Result<CoreTransactionBroadcastOutcome, Error>!
            DispatchQueue.main.sync {
                result = Result {
                    try MainActor.assumeIsolated {
                        try SwiftDashSDKTransactionSender.submitChecked(signedBy: signer) {
                            onSubmit()
                            return outcome
                        }
                    }
                }
            }
            return try result.get()
        }
        return PreparedSend(txData: Data([0x01]), fee: 226,
                            txHashDisplay: Data(repeating: 0xab, count: 32), sdkTransaction: signed)
    }

    func testBIP70EnsureSendableRefusesASwitchBeforeThePost() async throws {
        let context = ActiveContext()
        let prepared = preparedSend(context) {}
        let wallet = SwiftDashSDKWalletSending()

        try await wallet.ensureSendable(prepared)

        context.mismatch = "network changed"
        do {
            try await wallet.ensureSendable(prepared)
            XCTFail("expected walletChanged")
        } catch {
            XCTAssertEqual(error as? BIP70Error, .walletChanged)
        }
    }

    func testBIP70BroadcastRefusesASwitchWithoutSubmitting() async throws {
        let context = ActiveContext()
        var submitted = 0
        let prepared = preparedSend(context) { submitted += 1 }
        let wallet = SwiftDashSDKWalletSending()

        context.mismatch = "wallet changed"
        do {
            _ = try await wallet.broadcast(prepared)
            XCTFail("expected walletChanged")
        } catch {
            XCTAssertEqual(error as? BIP70Error, .walletChanged)
        }
        XCTAssertEqual(submitted, 0)

        context.mismatch = nil
        _ = try await wallet.broadcast(prepared)
        XCTAssertEqual(submitted, 1)
    }

    /// A switch while the confirmation or the PIN prompt is up: the build is refused before
    /// anything is built (with no wallet bound in tests, a build would fail with another error).
    func testBIP70BuildRefusesASwitchSinceThePrepare() async {
        let context = ActiveContext()
        let signingContext = SwiftDashSDKWalletSending.SigningContext(signer: context.signer())
        let wallet = SwiftDashSDKWalletSending()
        let recipients = [(address: "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr", amountDuffs: UInt64(100_000))]

        context.mismatch = "wallet changed"
        do {
            _ = try await wallet.buildSignedTransaction(recipients: recipients, signingContext: signingContext)
            XCTFail("expected walletChanged")
        } catch {
            XCTAssertEqual(error as? BIP70Error, .walletChanged)
        }

        // The network switched between decoding the request and capturing the wallet.
        do {
            _ = try await wallet.buildSignedTransaction(
                recipients: recipients,
                signingContext: SwiftDashSDKWalletSending.SigningContext(signer: context.signer(), networkMatches: false))
            XCTFail("expected walletChanged")
        } catch {
            XCTAssertEqual(error as? BIP70Error, .walletChanged)
        }

        // No wallet was bound when the request was prepared: nothing to send from, now or after a
        // wallet binds, so the user is told to open the payment again.
        do {
            _ = try await wallet.buildSignedTransaction(
                recipients: recipients, signingContext: SwiftDashSDKWalletSending.SigningContext(signer: nil))
            XCTFail("expected openedWithoutWallet")
        } catch {
            XCTAssertEqual(error as? BIP70Error, .openedWithoutWallet)
        }
    }

    // MARK: Masternode unban

    private func request(walletId: Data) -> MasternodeUnbanViewModel.UpdateRequest {
        MasternodeUnbanViewModel.UpdateRequest(
            walletId: walletId, proTxHash: Data(repeating: 0x11, count: 32),
            operatorKey: .walletIndex(0), platformP2PPort: nil, operatorPayoutAddress: nil)
    }

    private final class Calls {
        var prepares: [SwiftDashSDKTransactionSender.SendSigner] = []
    }

    private func operations(_ calls: Calls) -> MasternodeUnbanViewModel.Operations {
        MasternodeUnbanViewModel.Operations(
            prepareUpdateService: { _, signer in
                calls.prepares.append(signer)
                let preview = MasternodeUnbanViewModel.Preview(
                    feeDuffs: 1, sizeBytes: 1, inputCount: 1, outputs: [], payloadFields: [], rawHex: "")
                return MasternodeUnbanViewModel.ReviewedTransaction(
                    makePreview: { preview },
                    send: { .accepted(txid: String(repeating: "cd", count: 32)) })
            })
    }

    /// A wallet or network switch while the PIN prompt is up: nothing is built.
    func testUnbanRefusesASwitchDuringThePINBeforeBuilding() async {
        let context = ActiveContext()
        let signer = context.signer()
        let calls = Calls()
        context.mismatch = "wallet changed"

        do {
            _ = try await MasternodeUnbanViewModel.performUpdate(
                request(walletId: signer.walletId), signer: signer, operations: operations(calls))
            XCTFail("expected signerChanged")
        } catch SwiftDashSDKTransactionSender.SendError.signerChanged {
        } catch {
            XCTFail("unexpected error \(error)")
        }
        XCTAssertTrue(calls.prepares.isEmpty)
    }

    /// Only the failures named as "nothing sent" may be retried; every other error, the SDK's
    /// included, may come after the submit and ends the unban as possibly sent.
    func testUnbanSendFailuresByWhatWentOut() {
        typealias VM = MasternodeUnbanViewModel
        typealias SendError = SwiftDashSDKTransactionSender.SendError

        XCTAssertEqual(VM.sendFailure(SendError.signerChanged), .walletChanged)
        // A network rejection may be sent again as a new transaction (decided 2026-12-12), even
        // though the SDK marks the rejected one not retryable.
        XCTAssertEqual(VM.sendFailure(SendError.transactionRejected(txid: "", reason: "")), .notSent)
        XCTAssertEqual(VM.sendFailure(SendError.walletNotReady("gone")), .notSent)
        XCTAssertEqual(VM.sendFailure(SendError.transactionStatusUnknown(txid: "", reason: "")), .mayHaveBeenSent)
        XCTAssertEqual(VM.sendFailure(SendError.invalidInput("")), .mayHaveBeenSent)
        XCTAssertEqual(VM.sendFailure(PlatformWalletError.transactionBroadcastUnconfirmed("no relay")), .mayHaveBeenSent)
        XCTAssertEqual(VM.sendFailure(PlatformWalletError.unknown("after the submit")), .mayHaveBeenSent)
        // The wallet's own answer decides an SDK error.
        XCTAssertEqual(VM.sendFailure(PlatformWalletError.unknown(
            "refused before the network", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true))), .notSent)
        XCTAssertEqual(VM.sendFailure(PlatformWalletError.unknown(
            "refused for good", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))), .refused)
        XCTAssertEqual(VM.sendFailure(PlatformWalletError.unknown(
            "may be out", payment: PlatformPaymentClass(delivery: .maybeSent, isRetryable: false))), .mayHaveBeenSent)
    }

    /// A sent or possibly-sent unban holds its node for an hour, per network, so a reopened sheet
    /// cannot send a second ProUpServTx before the first is mined; after that a retry is open.
    func testASentUnbanHoldsItsNodeForAnHour() throws {
        let suite = "BroadcastSignerTests.sentUnban"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var network = WalletEnvironment.NetworkKind.testnet
        let store = SentMasternodeUnbanStore(defaults: defaults, now: { now }, network: { network })
        let node = Data(repeating: 0x11, count: 32)
        let other = Data(repeating: 0x22, count: 32)

        XCTAssertFalse(store.isHeld(proTxHash: node))
        store.record(proTxHash: node)
        XCTAssertTrue(store.isHeld(proTxHash: node))
        XCTAssertFalse(store.isHeld(proTxHash: other))

        network = .mainnet
        XCTAssertFalse(store.isHeld(proTxHash: node), "another network's unban holds nothing")
        network = .testnet

        // Lifted through the key it was written under, even after a network switch.
        let hold = store.record(proTxHash: other)
        network = .mainnet
        store.release(hold)
        network = .testnet
        XCTAssertFalse(store.isHeld(proTxHash: other))
        XCTAssertTrue(store.isHeld(proTxHash: node))

        now = now.addingTimeInterval(SentMasternodeUnbanStore.holdInterval - 1)
        XCTAssertTrue(store.isHeld(proTxHash: node))
        now = now.addingTimeInterval(1)
        XCTAssertFalse(store.isHeld(proTxHash: node))
    }

    /// A rejection is one only when the wallet says the transaction never left.
    func testARejectionTheWalletClassesAsPossiblySentIsUnknown() {
        typealias Sender = SwiftDashSDKTransactionSender
        let maybe = PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)
        let never = PlatformPaymentClass(delivery: .notSent, isRetryable: true)

        XCTAssertEqual(Sender.classified(.rejected(txid: "t", reason: "r", payment: maybe)),
                       .unknown(txid: "t", reason: "r", payment: maybe))
        XCTAssertEqual(Sender.classified(.rejected(txid: "t", reason: "r", payment: never)),
                       .rejected(txid: "t", reason: "r", payment: never))
        XCTAssertEqual(Sender.classified(.rejected(txid: "t", reason: "r", payment: nil)),
                       .rejected(txid: "t", reason: "r", payment: nil))
        XCTAssertEqual(Sender.classified(.accepted(txid: "t")), .accepted(txid: "t"))
    }

    /// The node is held from before the submit and the hold is lifted only when nothing went
    /// out; a rejection the wallet classes as possibly sent keeps it.
    func testAnUnbanSendHoldsTheNodeUnlessNothingWentOut() throws {
        typealias VM = MasternodeUnbanViewModel
        typealias SendError = SwiftDashSDKTransactionSender.SendError
        let suite = "BroadcastSignerTests.sendHolding"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SentMasternodeUnbanStore(defaults: defaults, network: { .testnet })
        let node = Data(repeating: 0x33, count: 32)
        func reset() { if store.isHeld(proTxHash: node) { store.release(store.record(proTxHash: node)) } }

        var heldDuringSend = false
        XCTAssertEqual(try VM.sendHoldingNode(node, in: store) {
            heldDuringSend = store.isHeld(proTxHash: node)
            return .accepted(txid: "ok")
        }, "ok")
        XCTAssertTrue(heldDuringSend, "held before the submit")
        XCTAssertTrue(store.isHeld(proTxHash: node))

        let ends: [(String, () throws -> CoreTransactionBroadcastOutcome, Bool)] = [
            ("signer refusal", { throw SendError.signerChanged }, false),
            ("rejected", { .rejected(txid: "t", reason: "r", payment: nil) }, false),
            ("rejected, as the SDK classes it", { .rejected(txid: "t", reason: "r",
                                                            payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)) }, false),
            ("not sent, final", { throw PlatformWalletError.unknown(
                "x", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)) }, false),
            ("rejected, maybe sent", { .rejected(txid: "t", reason: "r",
                                                 payment: PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)) }, true),
            ("unknown", { .unknown(txid: "t", reason: "r", payment: nil) }, true),
            ("unclassified SDK error", { throw PlatformWalletError.unknown("after the submit") }, true),
        ]
        for (name, send, holds) in ends {
            reset()
            XCTAssertThrowsError(try VM.sendHoldingNode(node, in: store, send), name)
            XCTAssertEqual(store.isHeld(proTxHash: node), holds, name)
        }
    }

    /// The request's outputs must have been decoded for the network the captured wallet signs on.
    func testBIP70NetworkMatchesBothTheSelectionAndTheSigner() {
        typealias Sending = SwiftDashSDKWalletSending
        XCTAssertTrue(Sending.networkMatches(selected: .testnet, signerNetwork: .testnet, request: .testnet))
        XCTAssertFalse(Sending.networkMatches(selected: .devnet, signerNetwork: .testnet, request: .devnet),
                       "the host still runs the old network")
        XCTAssertFalse(Sending.networkMatches(selected: .mainnet, signerNetwork: .testnet, request: .testnet))
        XCTAssertTrue(Sending.networkMatches(selected: .testnet, signerNetwork: nil, request: .testnet))
        XCTAssertFalse(Sending.networkMatches(selected: .testnet, signerNetwork: .regtest, request: .testnet))
    }

    /// Only an unban that went out, or may have, holds its node.
    func testOnlyASentOrPossiblySentUnbanHoldsItsNode() {
        XCTAssertTrue(MasternodeUnbanViewModel.holdsNode(after: nil))
        XCTAssertTrue(MasternodeUnbanViewModel.holdsNode(after: .mayHaveBeenSent))
        XCTAssertFalse(MasternodeUnbanViewModel.holdsNode(after: .notSent))
        XCTAssertFalse(MasternodeUnbanViewModel.holdsNode(after: .walletChanged))
        XCTAssertFalse(MasternodeUnbanViewModel.holdsNode(after: .refused))
    }

    /// An ended unban sheet moves no money: the funding preflight leaves it as it is and no
    /// top-up is offered, while a live one still moves between ready and needing funds.
    func testAnEndedUnbanSheetOffersNoFunding() {
        typealias VM = MasternodeUnbanViewModel
        let enough = VM.topUpCredits

        XCTAssertEqual(VM.fundingPhase(from: .ready, terminal: true, fundsCoverFee: false), .ready)
        XCTAssertFalse(VM.allowsTopUp(terminal: true, shieldedAvailable: true, ceilingCredits: enough))

        XCTAssertEqual(VM.fundingPhase(from: .ready, terminal: false, fundsCoverFee: false), .needsFunds)
        XCTAssertEqual(VM.fundingPhase(from: .needsFunds, terminal: false, fundsCoverFee: true), .ready)
        XCTAssertEqual(VM.fundingPhase(from: .waitingForFunds, terminal: false, fundsCoverFee: false), .waitingForFunds)
        XCTAssertEqual(VM.fundingPhase(from: .waitingForFunds, terminal: false, fundsCoverFee: true), .ready)
        XCTAssertEqual(VM.fundingPhase(from: .toppingUp, terminal: false, fundsCoverFee: true), .toppingUp)
        XCTAssertTrue(VM.allowsTopUp(terminal: false, shieldedAvailable: true, ceilingCredits: enough))
        XCTAssertFalse(VM.allowsTopUp(terminal: false, shieldedAvailable: true, ceilingCredits: enough - 1))
    }

    /// The transaction is built with the signer captured before the PIN, the one its broadcast
    /// is checked against (`broadcast(_:signedBy:)`), with review on or off.
    func testUnbanBuildsWithTheSignerCapturedBeforeThePIN() async throws {
        let context = ActiveContext()
        let signer = context.signer()
        let calls = Calls()

        _ = try await MasternodeUnbanViewModel.performUpdate(
            request(walletId: signer.walletId), signer: signer, operations: operations(calls))
        XCTAssertEqual(calls.prepares.map(\.walletId), [signer.walletId])

        // The captured signer still answers the live check after the build, so a switch while
        // the SDK builds or the review is up refuses the broadcast.
        context.mismatch = "network changed"
        XCTAssertEqual(calls.prepares.first?.currentMismatch(), "network changed")
    }
}
