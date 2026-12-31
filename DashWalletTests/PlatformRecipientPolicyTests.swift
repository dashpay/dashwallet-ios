//
//  PlatformRecipientPolicyTests.swift
//  DashWalletTests
//
//  Paying someone else's Platform address: which address types the app
//  recognises, which the network's protocol version lets it pay, and that a
//  refusal comes before the PIN.
//

import Combine
import Foundation
import SwiftDashSDK
import XCTest
@testable import dashpay

/// Platform addresses of every type, spelled from their parts; the new Send's tests use them too.
enum PlatformAddressSample {
    static let hash20 = Data(repeating: 0x11, count: 20)
    static let hash32 = Data(repeating: 0x22, count: 32)

    static func address(_ typeByte: UInt8, _ hash: Data, isMainnet: Bool) -> String {
        Bech32m.encode(hrp: isMainnet ? "dash" : "tdash", data: Data([typeByte]) + hash)!
    }

    static func p2pkh(isMainnet: Bool) -> String { address(0xb0, hash20, isMainnet: isMainnet) }
    static func p2sh(isMainnet: Bool) -> String { address(0x80, hash20, isMainnet: isMainnet) }
    static func p2pqkh(isMainnet: Bool) -> String { address(0x00, hash32, isMainnet: isMainnet) }
    static func p2pqsh(isMainnet: Bool) -> String { address(0xd8, hash32, isMainnet: isMainnet) }
}

private typealias Sample = PlatformAddressSample

/// The network's protocol version as a test sets it. `afterRefresh` is what the network answers to a refresh.
@MainActor
final class FakeProtocolVersion: ProtocolVersionReading {
    var verifiedVersion: UInt32?
    /// What the refreshes answer, in order; none left keeps the version as it is.
    var afterRefresh: [UInt32?] = []
    private(set) var refreshes = 0
    /// When true, a refresh suspends until `release()`.
    var suspends = false
    private var pending: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { pending != nil }

    init(_ version: UInt32? = nil) { verifiedVersion = version }

    func refresh() async {
        refreshes += 1
        if suspends { await withCheckedContinuation { pending = $0 } }
        if !afterRefresh.isEmpty { verifiedVersion = afterRefresh.removeFirst() }
    }

    func release() {
        pending?.resume()
        pending = nil
    }
}

@MainActor
final class PlatformAddressRecognitionTests: XCTestCase {
    private func classify(_ text: String, isMainnet: Bool) -> DashAddressClassifier.Kind? {
        DashAddressClassifier.classifyBech32m(text, isMainnet: isMainnet)
    }

    func testEveryPlatformTypeIsRecognisedOnItsOwnNetworkOnly() {
        for isMainnet in [true, false] {
            let expected: [(String, String, DashAddressClassifier.PlatformGeneration)] = [
                (Sample.p2pkh(isMainnet: isMainnet), "1k", .classical),
                (Sample.p2sh(isMainnet: isMainnet), "1s", .classical),
                (Sample.p2pqkh(isMainnet: isMainnet), "1q", .postQuantum),
                (Sample.p2pqsh(isMainnet: isMainnet), "1m", .postQuantum)
            ]
            for (address, prefix, generation) in expected {
                XCTAssertTrue(address.hasPrefix((isMainnet ? "dash" : "tdash") + prefix), address)
                XCTAssertEqual(classify(address, isMainnet: isMainnet), .platform(generation), address)
                XCTAssertEqual(classify(address.uppercased(), isMainnet: isMainnet), .platform(generation), address)
                XCTAssertNil(classify(address, isMainnet: !isMainnet), address)
            }
        }
    }

    /// The bytes the SDK takes for each type: its storage type byte, not the address's wire one, then the hash.
    func testEveryPlatformTypeIsTheStorageBytesTheSDKTakes() throws {
        for isMainnet in [true, false] {
            let table: [(String, UInt8, Data)] = [
                (Sample.p2pkh(isMainnet: isMainnet), 0x00, Sample.hash20),
                (Sample.p2sh(isMainnet: isMainnet), 0x01, Sample.hash20),
                (Sample.p2pqkh(isMainnet: isMainnet), 0x02, Sample.hash32),
                (Sample.p2pqsh(isMainnet: isMainnet), 0x03, Sample.hash32)
            ]
            for (address, typeByte, hash) in table {
                for text in [address, address.uppercased()] {
                    let destination = try XCTUnwrap(
                        PlatformAddressDestination(bech32mAddress: text, onMainnet: isMainnet), text)
                    XCTAssertEqual(destination.storageBytes, Data([typeByte]) + hash, text)
                }
                XCTAssertEqual(try PlatformAddressText.storageBytes(fromBech32m: address), Data([typeByte]) + hash,
                               "the SDK reads the same bytes")
                XCTAssertNil(PlatformAddressDestination(bech32mAddress: address, onMainnet: !isMainnet), address)
            }
        }
        let shielded = Sample.address(0x10, Data(repeating: 7, count: 43), isMainnet: false)
        XCTAssertNil(PlatformAddressDestination(bech32mAddress: shielded, onMainnet: false))
        XCTAssertNil(DashAddressClassifier.decodeBech32m(shielded)?.platformGeneration)
    }

    func testATypeByteWithTheOtherFamilysLengthIsNoAddress() {
        for (typeByte, hash) in [
            (UInt8(0x00), Sample.hash20), (0xd8, Sample.hash20), (0xb0, Sample.hash32), (0x80, Sample.hash32),
            (0x02, Sample.hash32), (0x03, Sample.hash32), (0x00, Data(repeating: 1, count: 31)),
            (0xd8, Data(repeating: 1, count: 33))
        ] {
            XCTAssertNil(
                classify(Sample.address(typeByte, hash, isMainnet: true), isMainnet: true), "\(typeByte) \(hash.count)")
        }
    }

    func testADamagedAddressIsNoAddress() {
        var address = Sample.p2pqkh(isMainnet: true)
        address.replaceSubrange(address.index(before: address.endIndex)..., with: address.last == "q" ? "p" : "q")
        XCTAssertNil(classify(address, isMainnet: true))
    }

    /// The SDK refuses mixed case, so a payment would fail after the PIN.
    func testAnAddressOfMixedCaseIsNoAddress() {
        for address in [Sample.p2pkh(isMainnet: true), Sample.p2pqkh(isMainnet: true)] {
            let mixed = address.prefix(5) + address.dropFirst(5).uppercased()
            XCTAssertNil(classify(String(mixed), isMainnet: true), address)
            XCTAssertThrowsError(
                try PlatformAddressSyncCoordinator.outsideRecipient(bech32m: String(mixed), isMainnet: true))
        }
    }

    /// The gate of the QR scanner and of an opened link.
    func testALinkToAPostQuantumAddressIsAPayment() {
        let address = Sample.p2pqkh(isMainnet: WalletEnvironment.isMainnet)
        let link = ParsedPaymentURI.parse(paymentString: "dash:\(address)?amount=1.5")
        XCTAssertEqual(link.address, address)
        XCTAssertEqual(link.amount, 150_000_000)
        XCTAssertTrue(link.isValidDashPaymentIntent)

        let foreign = ParsedPaymentURI.parse(
            paymentString: "dash:\(Sample.p2pqkh(isMainnet: !WalletEnvironment.isMainnet))")
        XCTAssertFalse(foreign.isValidDashPaymentIntent)
    }

    /// History holds a recipient as its storage bytes.
    func testStorageBytesOfEveryTypeReadBackAsTheAddress() {
        for isMainnet in [true, false] {
            let table: [(UInt8, Data, String)] = [
                (0x00, Sample.hash20, Sample.p2pkh(isMainnet: isMainnet)),
                (0x01, Sample.hash20, Sample.p2sh(isMainnet: isMainnet)),
                (0x02, Sample.hash32, Sample.p2pqkh(isMainnet: isMainnet)),
                (0x03, Sample.hash32, Sample.p2pqsh(isMainnet: isMainnet))
            ]
            for (typeByte, hash, address) in table {
                XCTAssertEqual(
                    DashAddressClassifier.platformAddressText(
                        storageBytes: Data([typeByte]) + hash, isMainnet: isMainnet), address)
            }
        }
        for bytes in [Data(), Data([0x02]) + Sample.hash20, Data([0x00]) + Sample.hash32, Data([0x04]) + Sample.hash32] {
            XCTAssertNil(DashAddressClassifier.platformAddressText(storageBytes: bytes, isMainnet: true))
        }
    }

    // MARK: - What the transfer hands to the SDK

    func testATransferCarriesTheAddressAsStorageBytes() throws {
        for isMainnet in [true, false] {
            let table: [(String, Data)] = [
                (Sample.p2pkh(isMainnet: isMainnet), Data([0x00]) + Sample.hash20),
                (Sample.p2pqkh(isMainnet: isMainnet), Data([0x02]) + Sample.hash32),
                (Sample.p2pqsh(isMainnet: isMainnet), Data([0x03]) + Sample.hash32)
            ]
            for (address, bytes) in table {
                XCTAssertEqual(
                    try PlatformAddressSyncCoordinator.outsideRecipient(bech32m: address, isMainnet: isMainnet)
                        .storageBytes, bytes, address)
            }
        }
    }

    func testATransferRefusesAnotherNetworksAddressAndP2SH() {
        for address in [Sample.p2pkh(isMainnet: false), Sample.p2pqkh(isMainnet: false), "dash1nonsense"] {
            XCTAssertThrowsError(
                try PlatformAddressSyncCoordinator.outsideRecipient(bech32m: address, isMainnet: true)
            ) { error in
                guard case PlatformAddressSyncCoordinator.SendError.invalidDestination = error else {
                    return XCTFail("\(error)")
                }
            }
        }
        XCTAssertThrowsError(
            try PlatformAddressSyncCoordinator.outsideRecipient(bech32m: Sample.p2sh(isMainnet: true), isMainnet: true)
        ) { error in
            guard case PlatformAddressSyncCoordinator.SendError.p2shNotSupported = error else {
                return XCTFail("\(error)")
            }
        }
    }
}

@MainActor
final class PlatformRecipientPolicyTests: XCTestCase {
    private typealias Refusal = PlatformRecipientPolicy.Refusal

    private var classical: String { Sample.p2pkh(isMainnet: WalletEnvironment.isMainnet) }
    private var postQuantum: String { Sample.p2pqkh(isMainnet: WalletEnvironment.isMainnet) }

    // MARK: - The rule

    func testTheProtocolVersionDecidesWhichFamilyIsPaid() {
        let table: [(UInt32?, classical: Refusal?, postQuantum: Refusal?)] = [
            (nil, nil, .versionUnknown),
            (14, nil, .notActiveYet),
            (15, nil, .notActiveYet),
            (16, .retired, nil),
            (17, .retired, nil)
        ]
        for (version, classical, postQuantum) in table {
            let name = version.map(String.init) ?? "unknown"
            XCTAssertEqual(PlatformRecipientPolicy.refusal(for: .classical, verifiedVersion: version), classical, name)
            XCTAssertEqual(PlatformRecipientPolicy.refusal(for: .postQuantum, verifiedVersion: version), postQuantum, name)
        }
    }

    // MARK: - The wallet's own addresses

    func testTheProtocolVersionDecidesWhichOwnAddressIsFunded() {
        XCTAssertEqual(PlatformRecipientPolicy.ownFundingType(verifiedVersion: 14), .success(.classical))
        XCTAssertEqual(PlatformRecipientPolicy.ownFundingType(verifiedVersion: 15), .success(.classical))
        XCTAssertEqual(PlatformRecipientPolicy.ownFundingType(verifiedVersion: 16), .success(.postQuantum))
        XCTAssertEqual(PlatformRecipientPolicy.ownFundingType(verifiedVersion: 17), .success(.postQuantum))
    }

    func testNoOwnAddressIsFundedWhileTheVersionIsUnknown() {
        XCTAssertEqual(PlatformRecipientPolicy.ownFundingType(verifiedVersion: nil), .failure(.versionUnknown))
        XCTAssertFalse(PlatformRecipientPolicy.classicalOwnAddressRetired(verifiedVersion: nil))
    }

    func testReceiveShowsTheClassicalAddressAloneBelowProtocol16() {
        for version in [nil, 14, 15] as [UInt32?] {
            XCTAssertEqual(
                PlatformRecipientPolicy.ownReceiveAddresses(
                    verifiedVersion: version, classical: "classical", postQuantum: "post-quantum"),
                .init(current: "classical", retired: nil), "version \(String(describing: version))")
        }
    }

    func testReceiveShowsThePostQuantumAddressAboveTheClassicalFromProtocol16() {
        for version in [16, 17] as [UInt32] {
            XCTAssertEqual(
                PlatformRecipientPolicy.ownReceiveAddresses(
                    verifiedVersion: version, classical: "classical", postQuantum: "post-quantum"),
                .init(current: "post-quantum", retired: "classical"), "version \(version)")
        }
    }

    func testReceiveOffersNoAddressFromProtocol16UntilAPostQuantumOneExists() {
        // The classical address would not be credited, so it is not offered
        // in the post-quantum one's place.
        XCTAssertEqual(
            PlatformRecipientPolicy.ownReceiveAddresses(verifiedVersion: 16, classical: "classical", postQuantum: nil),
            .init(current: nil, retired: "classical"))
    }

    func testARefusalNamesThePrefixToAskForOnThisNetwork() {
        XCTAssertTrue(Refusal.notActiveYet.message(isMainnet: true).contains(" dash1k"))
        XCTAssertTrue(Refusal.notActiveYet.message(isMainnet: false).contains(" tdash1k"))
        XCTAssertTrue(Refusal.retired.message(isMainnet: true).contains(" dash1q"))
        XCTAssertTrue(Refusal.retired.message(isMainnet: false).contains(" tdash1q"))
    }

    func testTheNetworksOwnRefusalReadsAsTheRetiredAddress() {
        let refused = PlatformWalletError.consensusRejection(PlatformConsensusError(code: 10_830, kind: .basic), "text")
        XCTAssertEqual(PlatformRefusal.of(refused), .platformAddressTypeRetired)
        XCTAssertEqual(ShieldedTransferCoordinator.outsideRecipientError(refused) as? Refusal, .retired)

        let other = PlatformWalletError.consensusRejection(PlatformConsensusError(code: 10_504, kind: .basic), "text")
        XCTAssertNil(ShieldedTransferCoordinator.outsideRecipientError(other) as? Refusal)
        let unconfirmed = PlatformWalletError.shieldedSpendUnconfirmed("text")
        guard case PlatformWalletError.shieldedSpendUnconfirmed =
            ShieldedTransferCoordinator.outsideRecipientError(unconfirmed) else {
            return XCTFail("an unconfirmed result must stay one")
        }
    }

    // MARK: - Before the PIN

    private func coordinator(
        version: UInt32?, pinAsked: @escaping @MainActor () -> Void
    ) -> ShieldedTransferCoordinator {
        ShieldedTransferCoordinator(
            authorize: {
                pinAsked()
                throw DWIdentityAuthorizer.AuthError.cancelled
            },
            verifiedProtocolVersion: { version })
    }

    func testAPlatformSendIsRefusedBeforeThePin() async {
        let table: [(String, UInt32?, Refusal)] = [
            (postQuantum, nil, .versionUnknown), (postQuantum, 15, .notActiveYet), (classical, 16, .retired)
        ]
        for (address, version, refusal) in table {
            var pins = 0
            let coordinator = coordinator(version: version) { pins += 1 }
            await coordinator.performPlatformSend(destination: address, amountCredits: 1_000, maxFeeCredits: 1_000)
            XCTAssertEqual(pins, 0)
            XCTAssertEqual(coordinator.phase, .failed(refusal.localizedDescription))
        }
    }

    /// The network reaches 16 while the PIN prompt is open.
    func testAPlatformSendIsCheckedAgainAfterThePin() async {
        for before in [nil, 15] as [UInt32?] {
            var version = before
            let coordinator = ShieldedTransferCoordinator(
                authorize: { version = 16 }, verifiedProtocolVersion: { version })
            await coordinator.performPlatformSend(destination: classical, amountCredits: 1_000, maxFeeCredits: 1_000)
            XCTAssertEqual(coordinator.phase, .failed(Refusal.retired.localizedDescription))
        }
    }

    func testAnAllowedPlatformSendReachesThePin() async {
        let table: [(String, UInt32?)] = [(classical, nil), (classical, 15), (postQuantum, 16)]
        for (address, version) in table {
            var pins = 0
            let coordinator = coordinator(version: version) { pins += 1 }
            await coordinator.performPlatformSend(destination: address, amountCredits: 1_000, maxFeeCredits: 1_000)
            XCTAssertEqual(pins, 1, "\(address) \(String(describing: version))")
        }
    }

    /// A spend from Platform addresses with no confirmed fee to hold it to
    /// is never signed.
    func testASpendFromPlatformWithoutAConfirmedFeeIsRefusedBeforeThePin() async {
        let failed = ShieldedTransferCoordinator.Phase.failed(
            ShieldedTransferCoordinator.CoordinatorError.platformFeeUnavailable.localizedDescription)
        var pins = 0
        let send = coordinator(version: 15) { pins += 1 }
        await send.performPlatformSend(destination: classical, amountCredits: 1_000, maxFeeCredits: nil)
        XCTAssertEqual(send.phase, failed)
        let withdrawal = coordinator(version: 15) { pins += 1 }
        await withdrawal.performPlatformWithdraw(amountCredits: 1_000_000, maxFeeCredits: nil)
        XCTAssertEqual(withdrawal.phase, failed)
        XCTAssertEqual(pins, 0)
    }

    func testAnotherNetworksAddressIsRefusedBeforeThePin() async {
        var pins = 0
        let coordinator = coordinator(version: 16) { pins += 1 }
        await coordinator.performPlatformSend(
            destination: Sample.p2pqkh(isMainnet: !WalletEnvironment.isMainnet), amountCredits: 1_000, maxFeeCredits: 1_000)
        XCTAssertEqual(pins, 0)
        XCTAssertEqual(
            coordinator.phase,
            .failed(PlatformAddressSyncCoordinator.SendError.invalidDestination.localizedDescription))
    }

    func testAnUnshieldToSomeoneElseIsRefusedBeforeThePin() async {
        var pins = 0
        let coordinator = coordinator(version: 16) { pins += 1 }
        await coordinator.performUnshield(amountCredits: 1_000, quote: nil, toPlatformAddress: classical)
        XCTAssertEqual(pins, 0)
        XCTAssertEqual(coordinator.phase, .failed(Refusal.retired.localizedDescription))
    }

    /// The wallet's own address is not an outside recipient: the rule is not asked.
    func testAnUnshieldToTheOwnAddressIsNotJudged() async {
        var reads = 0
        let coordinator = ShieldedTransferCoordinator(
            authorize: { throw DWIdentityAuthorizer.AuthError.cancelled },
            verifiedProtocolVersion: { reads += 1; return 16 })
        await coordinator.performUnshield(amountCredits: 1_000, quote: nil)
        XCTAssertEqual(reads, 0)
        XCTAssertNotEqual(coordinator.phase, .failed(Refusal.retired.localizedDescription))
    }

    // MARK: - The Send screen

    func testTheAddressStepHoldsARefusedAddressUntilTheNetworkAcceptsIt() async throws {
        let client = Client(version: nil)
        let controller = WalletProtocolCompatibilityController(
            foregroundNotification: Notification.Name("test.willEnterForeground"))
        await controller.attach(client: client, network: "test").value
        let model = SendViewModel(protocolCompatibility: controller)

        model.addressText = postQuantum
        XCTAssertEqual(model.destination, .platform(.postQuantum))
        XCTAssertFalse(model.showsInvalidAddress)
        XCTAssertEqual(model.recipientRefusal, .versionUnknown)
        XCTAssertFalse(model.canAdvanceToAmount)

        client.version = 15
        await controller.refresh().value
        await waitUntil { model.recipientRefusal == .notActiveYet }
        XCTAssertFalse(model.canAdvanceToAmount)

        client.version = 16
        await controller.refresh().value
        await waitUntil { model.recipientRefusal == nil }
        XCTAssertTrue(model.canAdvanceToAmount)

        model.addressText = classical
        XCTAssertEqual(model.recipientRefusal, .retired)
        XCTAssertFalse(model.canAdvanceToAmount)
        XCTAssertFalse(model.canContinue)
        XCTAssertEqual(model.amountValidationMessage, Refusal.retired.localizedDescription)
    }

    /// Entering an address the last answer refuses asks the network again.
    func testARefusedPostQuantumAddressAsksTheNetworkAgain() async throws {
        let client = Client(version: 15)
        let controller = WalletProtocolCompatibilityController(
            foregroundNotification: Notification.Name("test.willEnterForeground"))
        await controller.attach(client: client, network: "test").value
        let model = SendViewModel(protocolCompatibility: controller)
        XCTAssertEqual(client.queries, 1)

        model.addressText = classical
        await controller.refresh().value
        XCTAssertEqual(client.queries, 2, "a payable address asks nothing: this one is the test's own")

        client.version = 16
        model.addressText = postQuantum
        await waitUntil { model.recipientRefusal == nil }
        XCTAssertEqual(client.queries, 3)
        XCTAssertTrue(model.canAdvanceToAmount)
    }

    /// Entering another address of the same type, or the same one again, is a retry.
    func testEnteringAPostQuantumAddressAgainAsksTheNetworkAgain() async throws {
        let isMainnet = WalletEnvironment.isMainnet
        for next in [postQuantum, Sample.p2pqsh(isMainnet: isMainnet)] {
            let client = Client(version: nil)
            let controller = WalletProtocolCompatibilityController(
                foregroundNotification: Notification.Name("test.willEnterForeground"))
            await controller.attach(client: client, network: "test").value
            let model = SendViewModel(protocolCompatibility: controller)
            model.addressText = postQuantum
            await waitUntil { client.queries == 2 }
            await controller.refresh().value
            XCTAssertEqual(model.recipientRefusal, .versionUnknown)

            client.version = 16
            model.addressText = next
            await waitUntil { model.recipientRefusal == nil }
            XCTAssertTrue(model.canAdvanceToAmount)
        }
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), line: line)
    }

    private final class Client: WalletProtocolCompatibilityClient {
        var version: UInt32?
        private(set) var queries = 0

        init(version: UInt32?) { self.version = version }

        func queryEpoch() async throws { queries += 1 }

        func protocolVersionInfo() throws -> ProtocolVersionInfo {
            let verified = version.map(String.init) ?? "null"
            return try JSONDecoder().decode(ProtocolVersionInfo.self, from: Data("""
                {"verifiedVersion":\(verified),"effectiveVersion":14,
                 "maximumSupportedVersion":16,"newerProtocolAvailable":false}
                """.utf8))
        }
    }
}
