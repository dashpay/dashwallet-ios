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
            walletId: Data(repeating: 0x5a, count: 32), network: .testnet) { self.mismatch }
    }
}

@MainActor
final class BroadcastSignerTests: XCTestCase {

    private func accepted() -> CoreTransactionBroadcastOutcome {
        .accepted(txid: String(repeating: "ab", count: 32))
    }

    // MARK: broadcast(_:signedBy:) — the check and the submit as one step

    func testAdmitBroadcastRefusesASwitchedSignerWithoutPreparing() throws {
        let context = ActiveContext()
        let signer = context.signer()
        let lifecycle = WalletLifecycleTransitionState()
        var prepared = 0

        context.mismatch = "wallet changed"
        XCTAssertThrowsError(try SwiftDashSDKTransactionSender.admitBroadcast(
            signedBy: signer, lifecycle: lifecycle) { prepared += 1 }) { error in
            guard case SwiftDashSDKTransactionSender.SendError.signerChanged = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertEqual(prepared, 0)
        XCTAssertEqual(lifecycle.coreBroadcastsInFlight, 0)

        context.mismatch = nil
        try SwiftDashSDKTransactionSender.admitBroadcast(signedBy: signer, lifecycle: lifecycle) { prepared += 1 }
        XCTAssertEqual(prepared, 1)
        XCTAssertEqual(lifecycle.coreBroadcastsInFlight, 1)
    }

    /// While a Core broadcast runs, nothing that replaces the active wallet or network begins,
    /// so the wallet checked before the submit is still the active one when the network answers.
    func testAWalletOrNetworkSwitchWaitsForTheBroadcastsInFlight() throws {
        let signer = ActiveContext().signer()
        let lifecycle = WalletLifecycleTransitionState()
        try SwiftDashSDKTransactionSender.admitBroadcast(signedBy: signer, lifecycle: lifecycle) {}

        let replacing: [WalletLifecycleTransitionState.Phase] = [
            .switchingNetwork(from: .mainnet, to: .testnet), .switchingWallet(targetName: nil),
            .removingWallet, .addingWallet(isImport: false), .wiping(title: nil),
        ]
        for next in replacing {
            XCTAssertFalse(lifecycle.tryBegin(next), "\(next.logLabel) began during a broadcast")
        }
        XCTAssertEqual(lifecycle.phase, .idle)

        lifecycle.endCoreBroadcast()
        XCTAssertTrue(lifecycle.tryBegin(.switchingWallet(targetName: nil)))
    }

    /// A broadcast is refused while a wallet is being opened, replaced or failed, and nothing is
    /// prepared for it.
    func testABroadcastIsRefusedOutsideIdle() {
        let signer = ActiveContext().signer()
        let lifecycle = WalletLifecycleTransitionState()
        XCTAssertTrue(lifecycle.tryBegin(.switchingWallet(targetName: nil)))
        var prepared = 0

        XCTAssertThrowsError(try SwiftDashSDKTransactionSender.admitBroadcast(
            signedBy: signer, lifecycle: lifecycle) { prepared += 1 }) { error in
            guard case SwiftDashSDKTransactionSender.SendError.walletNotReady = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
        XCTAssertEqual(prepared, 0)
        XCTAssertEqual(lifecycle.coreBroadcastsInFlight, 0)
    }

    /// A broadcast whose preparation fails is not left counted.
    func testAFailedPreparationEndsTheBroadcast() {
        let signer = ActiveContext().signer()
        let lifecycle = WalletLifecycleTransitionState()

        XCTAssertThrowsError(try SwiftDashSDKTransactionSender.admitBroadcast(
            signedBy: signer, lifecycle: lifecycle) { throw SwiftDashSDKTransactionSender.SendError.coinJoinMoveQuoteStale })
        XCTAssertEqual(lifecycle.coreBroadcastsInFlight, 0)
        XCTAssertTrue(lifecycle.tryBegin(.switchingWallet(targetName: nil)))
    }

    // MARK: BIP70 adapter

    /// A prepared send whose submit runs the check and the admission as `broadcast(_:signedBy:)`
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
                        let lifecycle = WalletLifecycleTransitionState()
                        defer { if lifecycle.coreBroadcastsInFlight > 0 { lifecycle.endCoreBroadcast() } }
                        return try SwiftDashSDKTransactionSender.admitBroadcast(
                            signedBy: signer, lifecycle: lifecycle) {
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
