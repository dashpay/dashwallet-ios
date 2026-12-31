import Combine
import Foundation
import UIKit
import XCTest
@testable import dashpay
@testable import SwiftDashSDK

final class PlatformDashConnectDataSourceTests: XCTestCase {
    // MARK: Consensus refusal of an identity update (AC-20b, ADR 0012)

    private static let refusedAt = Date(timeIntervalSince1970: 1_773_132_300)
    private static let consensusKinds: [PlatformConsensusError.Kind] = [.basic, .signature, .fee, .state]

    func testASDKConsensusRejectionOfEveryFamilyIsARefusalWithItsCode() {
        for (index, kind) in Self.consensusKinds.enumerated() {
            let code = UInt32(10_000 + index * 10_000 + 212)
            let error = SDKError.consensusRejection(PlatformConsensusError(code: code, kind: kind), "rendered text")
            XCTAssertEqual(
                PlatformDashConnectDataSource.consensusRefusal(from: error, at: Self.refusedAt),
                AppConnect.ConsensusRefusal(code: code, at: Self.refusedAt), "SDKError \(kind)")
        }
    }

    func testAPlatformWalletConsensusRejectionOfEveryFamilyIsARefusalWithItsCode() {
        for (index, kind) in Self.consensusKinds.enumerated() {
            let code = UInt32(10_000 + index * 10_000 + 407)
            let error = PlatformWalletError.consensusRejection(PlatformConsensusError(code: code, kind: kind), "rendered text")
            XCTAssertEqual(
                PlatformDashConnectDataSource.consensusRefusal(from: error, at: Self.refusedAt),
                AppConnect.ConsensusRefusal(code: code, at: Self.refusedAt), "PlatformWalletError \(kind)")
        }
    }

    func testARefusalCarriesTheCodeAndTheDateAndNeverThePlatformMessage() throws {
        let message = "identity 4Xh9 has insufficient balance"
        let error = SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), message)
        let refusal = try XCTUnwrap(PlatformDashConnectDataSource.consensusRefusal(from: error, at: Self.refusedAt))
        XCTAssertFalse(String(describing: refusal).contains(message))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(refusal), as: UTF8.self).contains(message))
    }

    func testATimeoutOrATransportErrorIsNotARefusal() {
        let errors: [(String, Error)] = [
            ("SDK timeout", SDKError.timeout("deadline")),
            ("SDK network error", SDKError.networkError("connection lost")),
            ("URLError timed out", URLError(.timedOut)),
            ("URLError offline", URLError(.notConnectedToInternet)),
            ("cancelled", CancellationError()),
            ("wallet shutdown barrier", PlatformWalletError.shutdownIncomplete("busy")),
        ]
        for (name, error) in errors {
            XCTAssertNil(PlatformDashConnectDataSource.consensusRefusal(from: error, at: Self.refusedAt), name)
        }
    }

    func testAnUnknownOrUnconfirmedErrorIsNotARefusal() {
        let errors: [(String, Error)] = [
            ("SDK unknown", SDKError.unknown("???")),
            ("SDK internal", SDKError.internalError("oops")),
            ("SDK protocol", SDKError.protocolError("bad reply")),
            ("SDK invalid state", SDKError.invalidState("no sdk")),
            ("SDK not found", SDKError.notFound("identity")),
            ("SDK serialization", SDKError.serializationError("bad")),
            ("wallet unknown", PlatformWalletError.unknown("???")),
            ("wallet operation", PlatformWalletError.walletOperation("failed")),
            ("wallet broadcast unconfirmed", PlatformWalletError.transactionBroadcastUnconfirmed("maybe on the network")),
            ("wallet address nonce race (typed, no code)", PlatformWalletError.addressNonceMismatch("raced")),
            ("an error of the app", DashConnectPlatformError.approvalOutOfDate),
        ]
        for (name, error) in errors {
            XCTAssertNil(PlatformDashConnectDataSource.consensusRefusal(from: error, at: Self.refusedAt), name)
        }
    }

    func testMakeConnectionRequestCarriesExistingConnectionForMatchingContract() async {
        let existing = DAppConnection(
            id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F",
            name: "Yappr",
            url: "yap.pr",
            status: .active,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300)
        )
        let dataSource = PlatformDashConnectDataSource(
            // Explicit: the default follows the app's current network, and on
            // a fresh install that is mainnet, which the initializer rejects.
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: [existing]),
            activeWalletIdHex: { "wallet" }
        )

        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)

        var found = request.existingConnection
        XCTAssertNotNil(found?.scope, "a row from the published list names its scope")
        found?.scope = nil
        XCTAssertEqual(found, existing)
        XCTAssertEqual(request.appContractId, existing.id)
    }

    func testMakeConnectionRequestCarriesAConfirmingConnection() async {
        let existing = DAppConnection(
            id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F",
            name: "Yappr",
            url: "yap.pr",
            status: .confirming,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300)
        )
        let dataSource = PlatformDashConnectDataSource(
            // Explicit: the default follows the app's current network, and on
            // a fresh install that is mainnet, which the initializer rejects.
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: [existing]),
            activeWalletIdHex: { "wallet" }
        )

        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)

        var found = request.existingConnection
        XCTAssertNotNil(found?.scope, "a row from the published list names its scope")
        found?.scope = nil
        XCTAssertEqual(found, existing)
    }

    /// A Refused attempt connected nothing: the sheet of a new request does
    /// not offer it as the connection to sign in to again.
    func testMakeConnectionRequestDoesNotCarryARefusedAttempt() async {
        let refused = DAppConnection(
            id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F",
            name: "Yappr",
            url: "yap.pr",
            status: .refused,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300)
        )
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: [refused]),
            activeWalletIdHex: { "wallet" }
        )

        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)

        XCTAssertEqual(request.appContractId, refused.id)
        XCTAssertNil(request.existingConnection)
    }

    /// A sheet whose details could not be read says so: a failed read is
    /// not details with only the app's id, which would replace the ones
    /// shown.
    func testConnectionDetailsThatCouldNotBeReadAreUnknown() async {
        let existing = DAppConnection(
            id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F", name: "Yappr", url: "yap.pr", status: .active,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300))
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: [existing]),
            activeWalletIdHex: { "wallet" }
        )
        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)
        let scope = request.existingConnection?.scope
        XCTAssertNotNil(scope)
        // No SDK runs in tests: the identity cannot be read.
        let details = await dataSource.connectionDetails(id: existing.id, scope: scope)
        XCTAssertNil(details)
    }

    /// On every network, before the body, the version or the network is read.
    func testEveryLegacyUriIsRefusedOnEveryNetwork() async {
        for network in [DashConnectNetwork.mainnet, .testnet, .devnet] {
            let dataSource = PlatformDashConnectDataSource(
                supportedNetwork: network,
                store: TestDashConnectStore(initialConnections: []),
                activeWalletIdHex: { "wallet" }
            )
            for uri in DashConnectUriTests.legacyUris {
                do {
                    _ = try await dataSource.parseQR(" \(uri)\n")
                    XCTFail("\(uri) was taken on \(network)")
                } catch {
                    XCTAssertEqual(error as? AppConnect.Refusal, AppConnect.legacyCodeRefusal, "\(uri) on \(network)")
                }
            }
        }
    }

    func testMakeConnectionRequestReturnsNilForUnknownContract() async throws {
        let existing = DAppConnection(
            id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F",
            name: "Yappr",
            url: "yap.pr",
            status: .active,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300)
        )
        let dataSource = PlatformDashConnectDataSource(
            // Explicit: the default follows the app's current network, and on
            // a fresh install that is mainnet, which the initializer rejects.
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: [existing]),
            activeWalletIdHex: { "wallet" }
        )
        let request = try makeLoginRequest(
            contractId: Data(repeating: 0x44, count: 32),
            label: "Something else"
        )

        let connectionRequest = await dataSource.makeConnectionRequest(from: request)

        XCTAssertNil(connectionRequest.existingConnection)
    }

    func testParseQRTurnsAConnectRequestForItsNetworkIntoALoginThatKeepsTheRequest() async throws {
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .devnet,
            store: TestDashConnectStore(initialConnections: []),
            activeWalletIdHex: { "wallet" }
        )
        let uri = DashConnectUriTests.connectVectorUri

        let qr = try await dataSource.parseQR(uri)

        let request = qr
        XCTAssertEqual(request.network, .devnet)
        XCTAssertEqual(request.appConnect, try DashConnectUri.parseConnectRequest(uri))
    }

    func testParseQRRefusesAConnectRequestForAnotherNetwork() async {
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: []),
            activeWalletIdHex: { "wallet" }
        )

        do {
            _ = try await dataSource.parseQR(DashConnectUriTests.connectVectorUri)
            XCTFail("a devnet request was accepted by a testnet wallet")
        } catch {
            XCTAssertEqual(
                error as? DashConnectPlatformError,
                .unsupportedRequestNetwork(expected: .testnet, actual: .devnet)
            )
        }
    }

    func testParseQRAsksForANewerWalletForAnUnknownDashpayVerb() async {
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: TestDashConnectStore(initialConnections: []),
            activeWalletIdHex: { "wallet" }
        )

        do {
            _ = try await dataSource.parseQR("dashpay://sign?v=3")
            XCTFail("an unknown dashpay verb was accepted")
        } catch {
            XCTAssertEqual(error as? DashConnectMockError, .needsNewerWallet)
        }
    }

    private func makeLoginRequest(contractId: Data, label: String) throws -> DashKeyRequest {
        DashKeyRequest(
            appEphemeralPubKey: try Secp256k1.compressedPublicKey(privateKey: Data(repeating: 0x01, count: 32)),
            contractId: contractId,
            label: label,
            network: .testnet
        )
    }

}

private extension AppConnect.GrantPlan {
    static let sample = AppConnect.GrantPlan(
        appId: Data(repeating: 0xA1, count: 32), appEphemeralPubKeyHash: Data(repeating: 0xEE, count: 20),
        auth: [], encryption: [], connectionId: nil, identityHint: nil, createdAt: 0)
}

private final class TestDashConnectStore: DashConnectStore {
    private var connections: [DAppConnection]

    init(initialConnections: [DAppConnection] = []) {
        self.connections = initialConnections
    }

    func load() -> [DAppConnection] {
        connections
    }

    func save(_ connections: [DAppConnection]) {
        self.connections = connections
    }

    var scopeKey: String? { nil }

    func pinned(toWalletIdHex walletIdHex: String) -> any DashConnectStore { self }
}

/// What a disconnect and an approval say, and what they may not overlap.
@MainActor
final class ConnectionsViewModelPurchaseTests: XCTestCase {
    /// Polls `condition` until it holds or `timeout` elapses.
    ///
    /// The view model works in unstructured `Task`s and the data source runs
    /// off the main actor, so there is no handle to await.
    func testAFailedDisconnectIsReportedInsteadOfLookingLikeASuccess() async {
        let spy = PurchaseApprovalSpy()
        spy.disconnectFailure = PurchaseSpyError.refused
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.disconnect(Self.connection)
        XCTAssertTrue(viewModel.isDisconnecting)
        // A second tap while the first is still out must not start another.
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting }

        XCTAssertEqual(spy.disconnectedIds, [Self.connection.id])
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertEqual(viewModel.message?.text.contains("spy refused"), true)
    }

    func testASuccessfulDisconnectReportsNothing() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        var shown = Self.connection
        shown.scope = "wallet-a t"
        viewModel.disconnect(shown)
        await waitUntil { !viewModel.isDisconnecting }

        XCTAssertEqual(spy.disconnectedIds, [Self.connection.id])
        XCTAssertEqual(spy.disconnectedScopes, ["wallet-a t"], "the row goes back with the scope it was shown for")
        XCTAssertNil(viewModel.message)
    }

    /// One disconnect turns off everything it can; it asks no second
    /// question, so the data source is called once and nothing is left on
    /// screen to answer.
    func testADisconnectAsksNoSecondQuestion() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 5)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertNil(viewModel.message, "nothing to answer after a disconnect that turned everything off")
        XCTAssertEqual(spy.disconnectedIds, [Self.connection.id], "one call, no follow-up")
    }

    /// A clean disconnect that also turned off keys no approval names says
    /// how many, under a neutral title.
    func testADisconnectThatTurnedOffUnrecordedKeysSaysHowMany() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 5, unrecordedKeysTurnedOff: 2)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertEqual(viewModel.message?.kind, .notice)
        let text = viewModel.message?.text ?? ""
        XCTAssertTrue(text.contains("no record of giving (2)"), text)
    }

    /// A disconnect that stopped part-way says what is still live, and
    /// Disconnect can run again.
    func testADisconnectThatStoppedPartWayNamesWhatIsStillLiveAndCanRunAgain() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 10, keysStillLive: 13)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }
        XCTAssertEqual(viewModel.message?.text.contains("13"), true, "the message names how many keys are still live")

        viewModel.message = nil
        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 13)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 2 }
        XCTAssertEqual(spy.disconnectedIds.count, 2, "Disconnect runs again")
        XCTAssertNil(viewModel.message)
    }

    /// A confirmed disconnect that cannot run now says why.
    func testADisconnectThatCannotRunNowSaysWhy() {
        let viewModel = ConnectionsViewModel(dataSource: PurchaseApprovalSpy(), featureUnavailable: false)
        viewModel.isApproving = true
        viewModel.disconnect(Self.connection)
        XCTAssertFalse(viewModel.isDisconnecting)
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertEqual(viewModel.message?.text.contains("in progress"), true)
    }

    func testADisconnectThatCouldNotCheckSomeKeysSaysSo() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 3, keysNotChecked: 4)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertEqual(viewModel.message?.text.contains("4"), true)
    }

    /// AC-18: keys whose bounds are unknown stay on the identity; the text
    /// must not claim the disconnect is complete.
    func testADisconnectThatCouldNotCheckSomeKeysDoesNotSayDisconnected() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 3, keysNotChecked: 4)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertEqual(viewModel.message?.text.hasPrefix("Disconnected.") == false, true, "text: \(viewModel.message?.text ?? "nil")")
    }

    /// Keys a disconnect could not tell to be the app's are said to be left
    /// on; the text claims nothing about the connection's row, which may go.
    func testKeysThatCouldNotBeCheckedAreSaidToBeLeftOn() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 1, keysNotChecked: 2)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        let text = viewModel.message?.text ?? ""
        XCTAssertTrue(text.contains("(2), so it left them on"), text)
        XCTAssertFalse(text.contains("stays listed"), text)
    }

    /// Keys another app of the same developer may hold: their own text,
    /// pointing to the key's row, without a retry hint, and not an error.
    func testAKeyNotAttributableIsReportedWithoutARetryHint() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 1, keysNotAttributable: 1)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        let text = viewModel.message?.text ?? ""
        XCTAssertEqual(viewModel.message?.kind, .notice)
        XCTAssertEqual(viewModel.message?.title, "Disconnected", "not titled Success over keys left on")
        XCTAssertTrue(text.contains("may belong to another app of the same developer"), text)
        XCTAssertTrue(text.contains("its own row"), text)
        XCTAssertFalse(text.contains("again later"), text)
    }

    /// R13: a fence left on can still let the sign-in land: an error.
    func testADisconnectThatLeftAFenceOnIsReportedAsAFailure() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(fencesNotPlaced: 1)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertEqual(viewModel.message?.kind, .error)
        let text = viewModel.message?.text.lowercased() ?? ""
        XCTAssertTrue(text.contains("sign-in") && text.contains("may still"), "says the sign-in may still land: \(text)")
        XCTAssertTrue(text.contains("disconnect") && text.contains("again"), "asks to disconnect again: \(text)")
    }

    /// T32 (F3): a fence placed and left on cannot let the sign-in land; the
    /// connection ends Disconnected and this is not an error.
    func testADisconnectThatLeftOnlyPlacedFencesOnShowsNoError() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 3, fencesLeftOn: 2)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertNotEqual(viewModel.message?.kind, .error, "text: \(viewModel.message?.text ?? "nil")")
        XCTAssertEqual(viewModel.message?.text.contains("stays listed") ?? false, false)
    }

    private static let responseMayAppearNote = "The app's keys are off. Its response may still appear; "
        + "an App Connect approval or disconnect on this identity after it appears deletes it."
    /// The note behind a warning that keys stay on: it does not say they are off.
    private static let responseMayAppearAfterWarning = "The app's response may still appear; "
        + "an App Connect approval or disconnect on this identity after it appears deletes it."

    /// AC-02: the response was kept because its publish is unresolved; the
    /// keys are off, so this is a notice carrying the note alone.
    func testADisconnectThatKeptAResponseMayAppearSaysSoAsANotice() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        var result = DashConnectDisconnectResult(keysTurnedOff: 3)
        result.responsesMayAppear = true
        spy.disconnectResult = result
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        XCTAssertEqual(viewModel.message?.kind, .notice)
        XCTAssertEqual(viewModel.message?.text, Self.responseMayAppearNote)
    }

    /// AC-02: the note comes last, after a blank line, behind the warning,
    /// and does not say the keys are off when some stay on.
    func testTheResponseMayAppearNoteComesLastAfterAWarning() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        var result = DashConnectDisconnectResult(keysTurnedOff: 10, keysStillLive: 2)
        result.responsesMayAppear = true
        spy.disconnectResult = result
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        let warning = "Not every key was turned off: 2 still on your identity. "
            + "The connection stays listed; disconnect it again to turn them off."
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertEqual(viewModel.message?.text, warning + "\n\n" + Self.responseMayAppearAfterWarning)
    }

    /// AC-02: the same behind the warning that some fences may not be placed.
    func testTheResponseMayAppearNoteDoesNotSayTheKeysAreOffBehindAFenceWarning() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        var result = DashConnectDisconnectResult(keysTurnedOff: 3, fencesNotPlaced: 1)
        result.responsesMayAppear = true
        spy.disconnectResult = result
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        let text = viewModel.message?.text ?? ""
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertTrue(text.hasSuffix("\n\n" + Self.responseMayAppearAfterWarning), text)
        XCTAssertFalse(text.contains("keys are off"), text)
    }

    /// Keys left on that may be the app's (not checked, not attributable, on
    /// another identity): the note does not say the keys are off (CodeRabbit, #1414).
    func testTheResponseMayAppearNoteDoesNotSayTheKeysAreOffBehindKeysLeftOn() async {
        var notChecked = DashConnectDisconnectResult(keysTurnedOff: 3)
        notChecked.keysNotChecked = 1
        var notAttributable = DashConnectDisconnectResult(keysTurnedOff: 3)
        notAttributable.keysNotAttributable = 1
        var elsewhere = DashConnectDisconnectResult(keysTurnedOff: 3)
        elsewhere.keysOnAnotherIdentity = true
        for var result in [notChecked, notAttributable, elsewhere] {
            let spy = PurchaseApprovalSpy()
            let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
            result.responsesMayAppear = true
            spy.disconnectResult = result
            viewModel.disconnect(Self.connection)
            await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

            let text = viewModel.message?.text ?? ""
            XCTAssertTrue(text.hasSuffix("\n\n" + Self.responseMayAppearAfterWarning), "\(result): \(text)")
            XCTAssertFalse(text.contains("keys are off"), "\(result): \(text)")
        }
    }

    /// AC-08: no unresolved publish, no note: the message is what it was.
    func testNoNoteWhenNoResponseMayAppear() async {
        let spy = PurchaseApprovalSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 10, keysStillLive: 2)
        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting && spy.disconnectedIds.count == 1 }

        let text = viewModel.message?.text ?? ""
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertFalse(text.contains("may still appear"), text)
        XCTAssertTrue(text.hasSuffix("to turn them off."), text)
    }

    /// A disconnect that threw reports the error only, no note.
    func testAThrownDisconnectShowsNoResponseMayAppearNote() async {
        let spy = PurchaseApprovalSpy()
        spy.disconnectFailure = PurchaseSpyError.refused
        var result = DashConnectDisconnectResult(keysTurnedOff: 1)
        result.responsesMayAppear = true
        spy.disconnectResult = result
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.disconnect(Self.connection)
        await waitUntil { !viewModel.isDisconnecting }

        let text = viewModel.message?.text ?? ""
        XCTAssertEqual(viewModel.message?.kind, .error)
        XCTAssertTrue(text.hasPrefix("Could not disconnect: "), text)
        XCTAssertFalse(text.contains("may still appear"), text)
    }

    /// With the login unresolved the sheet's action asks again and approves
    /// nothing.
    func testAnUnresolvedLoginIsAskedForAgainInsteadOfApproved() async {
        let unresolved = ConnectionRequest(loginRequest: MockDashConnectDataSource.sampleLoginRequest)
        let resolved = Self.consent(identityId: "identity-a")
        let spy = LoginApprovalSpy(shown: [unresolved, resolved])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertEqual(viewModel.pendingRequest?.login, .unresolved)
        viewModel.approvePendingRequest()
        XCTAssertFalse(viewModel.isApproving, "an unresolved login cannot be approved")
        viewModel.retryPendingRequest()
        await waitUntil { !viewModel.isApproving }

        XCTAssertEqual(viewModel.pendingRequest, resolved)
        XCTAssertEqual(spy.approvedConsents, [])
        XCTAssertNil(viewModel.approveError)
    }

    func testApprovingALoginPassesTheRequestAsTheSheetShowedIt() async {
        let shown = Self.consent(identityId: "identity-a")
        let spy = LoginApprovalSpy(shown: [shown])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { viewModel.pendingRequest == nil }

        XCTAssertEqual(spy.approvedConsents, [shown])
        XCTAssertNil(viewModel.approveError)
    }

    /// An App Connect request, with a callback unless `withCallback` is
    /// false, approved from a scanned QR code or from a link opened on this
    /// phone.
    private func approveAppConnectRequest(
        byLink: Bool,
        withCallback: Bool = true
    ) async throws -> (opened: [URL], asked: URL?, message: ConnectionsScreenMessage?) {
        // The same v2 request either way; only the `cb` parameter is left out.
        let uri = "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62"
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest(
            withCallback ? uri : uri.components(separatedBy: "&cb=")[0])
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")], loginRequest: request)
        let opened = OpenedURLs()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, openURL: { opened.urls.append($0) })

        if byLink {
            viewModel.onURIReceived("login")
        } else {
            viewModel.onQRScanned("login")
        }
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { viewModel.pendingRequest == nil }
        XCTAssertEqual(spy.approvedConsents.count, 1)
        // The page cannot show an alert while the approve sheet is still up.
        XCTAssertNil(viewModel.message, "nothing is said before the sheet has gone")
        viewModel.approveSheetDismissed()
        return (opened.urls, viewModel.pendingReturn, viewModel.message)
    }

    /// The app of a scanned code is on another screen, and nothing returns
    /// to it from here: the user is told to go back to it.
    func testApprovingAScannedRequestSaysToGoBackToTheBrowser() async throws {
        let answered = try await approveAppConnectRequest(byLink: false)
        XCTAssertEqual(answered.message?.kind, .success)
        XCTAssertEqual(answered.message?.text.contains("App"), true, "names the app")
    }

    /// A link with a callback goes on to ask about the return instead.
    func testApprovingALinkWithACallbackSaysNothingOnThePage() async throws {
        let answered = try await approveAppConnectRequest(byLink: true)
        XCTAssertNotNil(answered.asked)
        XCTAssertNil(answered.message)
    }

    /// A login QR opened with the iPhone Camera arrives as a link with no
    /// callback: nothing returns to the app, so the user is told as for a scan.
    func testApprovingALinkWithNoCallbackSaysToGoBackToTheBrowser() async throws {
        let answered = try await approveAppConnectRequest(byLink: true, withCallback: false)
        XCTAssertNil(answered.asked)
        XCTAssertEqual(answered.message?.kind, .success)
    }

    /// An approval that failed connected nothing, and says so on the sheet only.
    func testAFailedScannedApprovalDoesNotSayConnected() async {
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")])
        spy.approveFailures = [DashConnectPlatformError.noIdentity]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }

        XCTAssertNotNil(viewModel.pendingRequest, "the sheet stays up")
        viewModel.denyPendingRequest(asksToReturn: false)
        viewModel.approveSheetDismissed()
        XCTAssertNil(viewModel.message)
    }

    /// A QR code scanned off another screen is answered there: opening the
    /// callback on this phone would start an unrelated session of the app.
    func testApprovingAScannedAppConnectRequestDoesNotOpenItsCallback() async throws {
        let answered = try await approveAppConnectRequest(byLink: false)
        XCTAssertEqual(answered.opened, [])
        XCTAssertNil(answered.asked, "nothing to ask about either")
    }

    /// A link opened by the app on this phone returns to it when answered,
    /// once the user says yes on the sheet.
    func testApprovingALinkedAppConnectRequestAsksAboutItsCallback() async throws {
        let answered = try await approveAppConnectRequest(byLink: true)
        XCTAssertEqual(answered.opened, [])
        XCTAssertEqual(answered.asked?.host, "yap.pr")
        XCTAssertEqual(answered.asked?.absoluteString.contains("ac=ok"), true)
    }

    /// An attempt failed, the next one was cancelled at the PIN prompt, and
    /// the user then closed the sheet: the app hears the user's last answer,
    /// a decline, not the earlier failure.
    func testClosingTheSheetAfterACancelledRetryReportsADecline() async throws {
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest(
            "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62")
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")], loginRequest: request)
        spy.approveFailures = [DashConnectPlatformError.noIdentity, DashConnectPlatformError.authorizationCancelled]
        let opened = OpenedURLs()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, openURL: { opened.urls.append($0) })

        viewModel.onURIReceived("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }
        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 2 && !viewModel.isApproving }
        viewModel.denyPendingRequest(asksToReturn: true)

        XCTAssertEqual(opened.urls, [])
        XCTAssertEqual(viewModel.pendingReturn?.absoluteString.contains("ac=declined"), true)
    }

    /// The request was refused when the user tapped Approve, after the sheet
    /// had shown where it returns: closing the sheet tells the app why.
    func testClosingTheSheetAfterARefusalAtApprovalReportsTheRefusal() async throws {
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest(
            "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62")
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")], loginRequest: request)
        spy.approveFailures = [AppConnect.Refusal(.stale, "The request is too old.")]
        let opened = OpenedURLs()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, openURL: { opened.urls.append($0) })

        viewModel.onURIReceived("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }
        XCTAssertEqual(viewModel.pendingRequest?.login.isApprovable, false)
        viewModel.denyPendingRequest(asksToReturn: true)

        // The return is asked about first, as every return is.
        XCTAssertEqual(opened.urls, [])
        XCTAssertEqual(viewModel.pendingReturn?.absoluteString.contains("ac=stale"), true)
    }

    /// Another identity became active, or the network answers with the other
    /// login, while the sheet was up: nothing is approved on the old sheet,
    /// and the user decides again on what is true now.
    func testAnApprovalThatIsOutOfDateShowsTheRequestAgainAsItStands() async {
        let shown = Self.consent(identityId: "identity-a")
        let current = Self.consent(identityId: "identity-b")
        let spy = LoginApprovalSpy(shown: [shown, current])
        spy.approveFailures = [DashConnectPlatformError.approvalOutOfDate]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { !viewModel.isApproving }

        XCTAssertEqual(viewModel.pendingRequest, current)
        XCTAssertEqual(viewModel.approveError, DashConnectPlatformError.approvalOutOfDate.localizedDescription)

        viewModel.approvePendingRequest()
        await waitUntil { viewModel.pendingRequest == nil }

        XCTAssertEqual(spy.approvedConsents, [shown, current])
        XCTAssertNil(viewModel.approveError)
    }

    /// The wallet could not check which login the network gets at approve
    /// time: the sheet is rebuilt. When it still cannot tell, the sheet says
    /// so itself and no error is added; when it can again, a note says why
    /// nothing was approved.
    func testAnApprovalThatCouldNotCheckTheLoginRebuildsTheSheet() async {
        let shown = Self.consent(identityId: "identity-a")
        var unresolved = shown
        unresolved.login = .unresolved
        unresolved.unresolvedLoginReason = "no nodes"
        let spy = LoginApprovalSpy(shown: [shown, unresolved, shown])
        spy.approveFailures = [DashConnectPlatformError.loginUnresolved, DashConnectPlatformError.loginUnresolved]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { !viewModel.isApproving }

        XCTAssertEqual(viewModel.pendingRequest, unresolved)
        XCTAssertNil(viewModel.approveError, "the sheet states the unresolved login itself")

        viewModel.retryPendingRequest()
        await waitUntil { viewModel.pendingRequest == shown }
        viewModel.approvePendingRequest()
        await waitUntil { !viewModel.isApproving }

        XCTAssertEqual(viewModel.pendingRequest, shown)
        XCTAssertEqual(viewModel.approveError, DashConnectPlatformError.loginUnresolved.localizedDescription)
    }

    /// A link that comes while a failed approval rebuilds the sheet is
    /// refused onto it; the rebuilt sheet then shows, not that refusal.
    func testARebuiltSheetSupersedesARefusalThatCameDuringTheRebuild() async {
        let shown = Self.consent(identityId: "identity-a")
        var unresolved = shown
        unresolved.login = .unresolved
        unresolved.unresolvedLoginReason = "no nodes"
        let spy = LoginApprovalSpy(shown: [shown, unresolved])
        spy.approveFailures = [DashConnectPlatformError.loginUnresolved]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        spy.holdsRebuild = true

        viewModel.approvePendingRequest()
        await waitUntil { spy.isRebuildSuspended }
        viewModel.onURIReceived("second")
        XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText)

        spy.releaseRebuild()
        await waitUntil { !viewModel.isApproving }
        XCTAssertEqual(viewModel.pendingRequest, unresolved)
        XCTAssertNil(viewModel.approveError, "the sheet states the unresolved login itself")
        XCTAssertNil(viewModel.anotherRequestNote)
    }

    private static func consent(identityId: String) -> ConnectionRequest {
        ConnectionRequest(
            loginRequest: MockDashConnectDataSource.sampleLoginRequest,
            appLabel: "App",
            appUrl: "",
            walletUsername: nil,
            walletIdentityId: identityId,
            existingConnection: nil,
            login: .appConnect(.sample))
    }

    private static let connection = DAppConnection(
        id: "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F", name: "App", url: "",
        status: .active, updatedAt: Date(timeIntervalSince1970: 1_000))

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// A `DashConnectDataSource` that records disconnects.
private final class PurchaseApprovalSpy: DashConnectDataSource {
    /// Guards every stored property: the protocol's methods are nonisolated,
    /// so they run off the main actor the test asserts from.
    private let lock = NSLock()

    var listing: AnyPublisher<DashConnectListing, Never> {
        Just(DashConnectListing(scope: nil, rows: [], disconnected: [])).eraseToAnyPublisher()
    }

    func parseQR(_ content: String) async throws -> DashKeyRequest {
        throw PurchaseSpyError.unsupported
    }

    func makeConnectionRequest(from loginRequest: DashKeyRequest) async -> ConnectionRequest {
        XCTFail("makeConnectionRequest is not part of the disconnect flow")
        return ConnectionRequest(loginRequest: loginRequest)
    }

    func approveLogin(_ request: DashKeyRequest, consent: ConnectionRequest) async throws -> DAppConnection {
        throw PurchaseSpyError.unsupported
    }

    private var storedDisconnectFailure: Error?
    private var storedDisconnectedIds: [String] = []
    private var storedDisconnectedScopes: [String?] = []

    var disconnectFailure: Error? {
        get { lock.withLock { storedDisconnectFailure } }
        set { lock.withLock { storedDisconnectFailure = newValue } }
    }

    var disconnectedIds: [String] {
        lock.withLock { storedDisconnectedIds }
    }

    var disconnectedScopes: [String?] {
        lock.withLock { storedDisconnectedScopes }
    }

    private var storedDisconnectResult = DashConnectDisconnectResult()

    /// What a successful disconnect reports.
    var disconnectResult: DashConnectDisconnectResult {
        get { lock.withLock { storedDisconnectResult } }
        set { lock.withLock { storedDisconnectResult = newValue } }
    }

    func disconnect(id: String, scope: String?) async throws -> DashConnectDisconnectResult {
        let (failure, result) = lock.withLock { () -> (Error?, DashConnectDisconnectResult) in
            storedDisconnectedIds.append(id)
            storedDisconnectedScopes.append(scope)
            return (storedDisconnectFailure, storedDisconnectResult)
        }
        if let failure { throw failure }
        return result
    }

    func remove(id: String, scope: String?) async {
        XCTFail("remove is not part of the disconnect flow")
    }
}

/// A `DashConnectDataSource` for the login approval: every QR is the sample
/// login, each resolution of it hands out the next request in `shown` (the
/// last one from then on), and approvals are recorded with what they carried.
private final class LoginApprovalSpy: DashConnectDataSource {
    /// Guards every stored property: the protocol's methods are nonisolated,
    /// so they run off the main actor the test asserts from.
    private let lock = NSLock()
    private var shown: [ConnectionRequest]
    private var storedApproveFailures: [Error] = []
    private var storedApprovedConsents: [ConnectionRequest] = []

    private let loginRequest: DashKeyRequest

    init(shown: [ConnectionRequest], loginRequest: DashKeyRequest = MockDashConnectDataSource.sampleLoginRequest) {
        self.shown = shown
        self.loginRequest = loginRequest
    }

    /// Thrown by the approvals in order, one each; later approvals succeed.
    var approveFailures: [Error] {
        get { lock.withLock { storedApproveFailures } }
        set { lock.withLock { storedApproveFailures = newValue } }
    }

    var approvedConsents: [ConnectionRequest] {
        lock.withLock { storedApprovedConsents }
    }


    /// The disconnected apps the page lists; `nil` reads as unreadable.
    var history: [DisconnectedConnection] = []
    /// The connections the page lists.
    var rows: [DAppConnection] = []
    private var storedSuspendsApproval = false
    private var storedIsApprovalSuspended = false
    private var approvalGate: CheckedContinuation<Void, Never>?

    /// When true, `approveLogin` suspends after recording its consent, until
    /// `releaseApproval()`.
    var suspendsApproval: Bool {
        get { lock.withLock { storedSuspendsApproval } }
        set { lock.withLock { storedSuspendsApproval = newValue } }
    }

    var isApprovalSuspended: Bool {
        lock.withLock { storedIsApprovalSuspended }
    }

    /// Lets a suspended `approveLogin` finish.
    func releaseApproval() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let waiting = approvalGate
            approvalGate = nil
            storedIsApprovalSuspended = false
            return waiting
        }
        waiting?.resume()
    }

    var listing: AnyPublisher<DashConnectListing, Never> {
        Just(DashConnectListing(scope: nil, rows: rows, disconnected: history)).eraseToAnyPublisher()
    }

    private var storedParseCount = 0
    private var storedParsedContents: [String] = []
    private var storedHoldsVersionRead = false
    private var versionGate: CheckedContinuation<UInt32, Error>?

    /// How many times a scanned or opened request was handed to the parser.
    var parseCount: Int { lock.withLock { storedParseCount } }
    /// What was handed to the parser, in order.
    var parsedContents: [String] { lock.withLock { storedParsedContents } }

    /// When true, `protocolVersion()` suspends until `releaseVersionRead`.
    var holdsVersionRead: Bool {
        get { lock.withLock { storedHoldsVersionRead } }
        set { lock.withLock { storedHoldsVersionRead = newValue } }
    }

    /// Whether a version read is suspended right now.
    var isVersionReadPending: Bool { lock.withLock { versionGate != nil } }

    /// Lets the suspended version read return `result`.
    func releaseVersionRead(_ result: Result<UInt32, Error>) {
        let waiting = lock.withLock { () -> CheckedContinuation<UInt32, Error>? in
            let waiting = versionGate
            versionGate = nil
            return waiting
        }
        waiting?.resume(with: result)
    }

    func protocolVersion() async throws -> UInt32 {
        guard holdsVersionRead else { throw PurchaseSpyError.unsupported }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { versionGate = continuation }
        }
    }

    private var storedParseFailure: Error?

    /// Thrown by every parse when set: the code does not read.
    var parseFailure: Error? {
        get { lock.withLock { storedParseFailure } }
        set { lock.withLock { storedParseFailure = newValue } }
    }

    func parseQR(_ content: String) async throws -> DashKeyRequest {
        let failure = lock.withLock { () -> Error? in
            storedParseCount += 1
            storedParsedContents.append(content)
            return storedParseFailure
        }
        if let failure { throw failure }
        return lock.withLock { storedLoginsByContent[content] } ?? loginRequest
    }

    private var storedLoginsByContent: [String: DashKeyRequest] = [:]

    /// What a given scanned content reads as, ahead of `parsed`.
    var loginsByContent: [String: DashKeyRequest] {
        get { lock.withLock { storedLoginsByContent } }
        set { lock.withLock { storedLoginsByContent = newValue } }
    }

    private var storedResolvedCount = 0
    private var storedResolvedLogins: [DashKeyRequest] = []
    /// Requests that went past the parse to be resolved for the sheet. A
    /// held request is parsed once before it waits, so the parse count does
    /// not tell whether it was taken.
    var resolvedCount: Int { lock.withLock { storedResolvedCount } }
    /// The logins that were resolved for the sheet, in order.
    var resolvedLogins: [DashKeyRequest] { lock.withLock { storedResolvedLogins } }

    private var storedHoldsRebuild = false
    private var rebuildGate: CheckedContinuation<Void, Never>?

    /// When true, `makeConnectionRequest` suspends until `releaseRebuild()`.
    var holdsRebuild: Bool {
        get { lock.withLock { storedHoldsRebuild } }
        set { lock.withLock { storedHoldsRebuild = newValue } }
    }

    /// Whether a rebuild is suspended right now.
    var isRebuildSuspended: Bool { lock.withLock { rebuildGate != nil } }

    /// Lets a suspended `makeConnectionRequest` finish.
    func releaseRebuild() {
        let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            let waiting = rebuildGate
            rebuildGate = nil
            return waiting
        }
        waiting?.resume()
    }

    func makeConnectionRequest(from loginRequest: DashKeyRequest) async -> ConnectionRequest {
        lock.withLock {
            storedResolvedCount += 1
            storedResolvedLogins.append(loginRequest)
        }
        if holdsRebuild {
            await withCheckedContinuation { continuation in
                lock.withLock { rebuildGate = continuation }
            }
        }
        return lock.withLock { shown.count > 1 ? shown.removeFirst() : shown[0] }
    }

    func approveLogin(_ request: DashKeyRequest, consent: ConnectionRequest) async throws -> DAppConnection {
        let (failure, suspends) = lock.withLock { () -> (Error?, Bool) in
            storedApprovedConsents.append(consent)
            return (storedApproveFailures.isEmpty ? nil : storedApproveFailures.removeFirst(), storedSuspendsApproval)
        }
        if suspends {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    approvalGate = continuation
                    storedIsApprovalSuspended = true
                }
            }
        }
        if let failure { throw failure }
        return MockDashConnectDataSource.sample(.active)
    }

    private var storedDisconnectCalls = 0
    private var storedRemovedIds: [String] = []

    /// How many times `disconnect` (the call that asks for the PIN and writes) was made.
    var disconnectCallCount: Int { lock.withLock { storedDisconnectCalls } }
    var removedIds: [String] { lock.withLock { storedRemovedIds } }

    func disconnect(id: String, scope: String?) async throws -> DashConnectDisconnectResult {
        lock.withLock { storedDisconnectCalls += 1 }
        throw PurchaseSpyError.unsupported
    }

    func remove(id: String, scope: String?) async {
        lock.withLock { storedRemovedIds.append(id) }
    }
}

/// The Connections page's tabs and connection sheet.
@MainActor
final class ConnectionsViewModelStatusTests: XCTestCase {
    private static func row(_ id: String, _ status: ConnectionStatus) -> DAppConnection {
        DAppConnection(
            id: id, name: id, url: "\(id).app", status: status, updatedAt: Date(timeIntervalSince1970: 10))
    }

    func testThePageListsEveryRow() async {
        let spy = ConnectionStatusSpy(rows: [
            Self.row("active", .active), Self.row("confirming", .confirming), Self.row("undelivered", .undelivered),
        ])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        XCTAssertFalse(viewModel.hasReadRows, "not known yet: no empty page")
        await waitUntil { viewModel.connections.count == 3 }
        XCTAssertTrue(viewModel.hasReadRows)

        XCTAssertEqual(viewModel.rows(for: .active).map(\.id), ["active", "confirming", "undelivered"])
        XCTAssertEqual(viewModel.rows(for: .active).map(\.status), [.active, .confirming, .undelivered])
    }

    func testALoginWithUnreadNamesIsNotHeldBehindAConnectionSheet() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)], history: [])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, usernameState: { .unknown })
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        viewModel.onURIReceived("login")

        XCTAssertFalse(viewModel.isWaitingForUsername, "the open sheet answers it")
        XCTAssertEqual(viewModel.connectionSheetMessage?.text, ConnectionsViewModel.usernameUnreadText)
        XCTAssertEqual(viewModel.shownConnection?.id, "app")
        XCTAssertNil(viewModel.message)

        // Still going away: the same.
        viewModel.hideConnection()
        viewModel.onURIReceived("login")
        XCTAssertFalse(viewModel.isWaitingForUsername)
    }

    func testARequestThatDoesNotReadLeavesTheConnectionSheetUp() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)], history: [])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        viewModel.onURIReceived("dashpay://connect?unparseable")
        await waitUntil { viewModel.connectionSheetMessage != nil }
        XCTAssertEqual(viewModel.shownConnection?.id, "app", "a request that does not read closes nothing")
        XCTAssertEqual(viewModel.connectionSheetMessage?.kind, .error, "and says so on the sheet")
        XCTAssertNil(viewModel.message)
    }

    func testARowsDisconnectOpensItsSheetAskingAtOnce() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        let item = viewModel.rows(for: .active)[0]

        viewModel.showConnection(item, asksToDisconnect: true)
        XCTAssertEqual(viewModel.shownConnection?.id, "app")
        XCTAssertTrue(viewModel.shownAsksToDisconnect)
        XCTAssertTrue(viewModel.takeDisconnectQuestion())

        viewModel.hideConnection()
        viewModel.showConnection(item)
        XCTAssertFalse(viewModel.shownAsksToDisconnect, "opening the row itself asks nothing")
    }

    func testARowsDisconnectThatCannotAskSaysWhyOnTheSheet() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.disconnectSucceeds = true
        spy.disconnectDelay = 300_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        let item = viewModel.rows(for: .active)[0]
        viewModel.showConnection(item, asksToDisconnect: true)
        viewModel.disconnect(try XCTUnwrap(item.connection))
        XCTAssertFalse(viewModel.takeDisconnectQuestion(), "a disconnect is already running")
        XCTAssertEqual(viewModel.connectionSheetMessage?.kind, .error)
        await waitUntil { !viewModel.isDisconnecting }
    }

    func testTheQuestionASheetWasOpenedForIsAskedOnce() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0], asksToDisconnect: true)
        XCTAssertTrue(viewModel.takeDisconnectQuestion())
        XCTAssertFalse(viewModel.takeDisconnectQuestion())
        XCTAssertNil(viewModel.connectionSheetMessage)
    }

    func testAScanWaitsForWhatSignsButSupersedesARequestStillResolving() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)], history: [])
        spy.disconnectSucceeds = true
        spy.disconnectDelay = 300_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        XCTAssertTrue(viewModel.mayScan())

        viewModel.onQRScanned("dashpay://connect?unparseable")
        XCTAssertTrue(viewModel.mayScan(), "a newer scan supersedes a request still resolving")
        // The unparseable request ends in its error.
        await waitUntil { viewModel.message != nil }
        viewModel.message = nil

        viewModel.disconnect(viewModel.connections[0])
        XCTAssertFalse(viewModel.mayScan())
        XCTAssertEqual(viewModel.message?.kind, .error, "the page says why the scanner did not open")
    }

    func testADisconnectClosesTheOpenSheetOnceItHasEnded() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.disconnectSucceeds = true
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        let item = viewModel.rows(for: .active)[0]
        viewModel.showConnection(item)
        viewModel.disconnect(try XCTUnwrap(item.connection))
        await waitUntil { viewModel.isDisconnecting }
        XCTAssertEqual(viewModel.shownConnection?.id, "app", "the sheet stays while the disconnect runs")
        await waitUntil { viewModel.shownConnection?.status == .disconnected || viewModel.shownConnection == nil }
        XCTAssertEqual(viewModel.shownConnection?.status, .disconnected)
        XCTAssertFalse(viewModel.isDisconnecting)
    }

    func testARequestRefusedDuringADisconnectIsSaidOnTheSheet() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)], history: [])
        spy.disconnectSucceeds = true
        spy.disconnectDelay = 300_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        let item = viewModel.rows(for: .active)[0]
        viewModel.showConnection(item)
        viewModel.disconnect(try XCTUnwrap(item.connection))
        await waitUntil { viewModel.isDisconnecting }
        viewModel.onURIReceived("dashpay://connect?unparseable")
        XCTAssertEqual(viewModel.connectionSheetMessage?.kind, .error, "the page's alert cannot show over the sheet")
        XCTAssertNil(viewModel.message)
        await waitUntil { !viewModel.isDisconnecting }
    }

    /// A disconnect from the sheet turns the sheet into the disconnected
    /// app's, which says what the disconnect reports; the page shows nothing.
    func testAReportAfterADisconnectOnTheSheetIsShownOnTheDisconnectedAppsSheet() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.disconnectSucceeds = true
        spy.disconnectResult = DashConnectDisconnectResult(keysTurnedOff: 1, keysNotChecked: 2)
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])

        viewModel.disconnectShown()
        await waitUntil { !viewModel.isDisconnecting && viewModel.shownConnection?.status == .disconnected }
        XCTAssertEqual(viewModel.shownConnection?.id, "app")
        XCTAssertEqual(viewModel.connectionSheetMessage?.kind, .notice)
        XCTAssertEqual(viewModel.connectionSheetMessage?.text.contains("2"), true)
        XCTAssertNil(viewModel.message, "not over the sheet")
    }

    func testAnExpiredRowIsListedUnderExpiredOnly() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("live", .active), Self.row("old", .expired)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { viewModel.connections.count == 2 }
        XCTAssertEqual(viewModel.rows(for: .active).map(\.id), ["live"])
        XCTAssertEqual(viewModel.rows(for: .expired).map(\.id), ["old"])
        XCTAssertEqual(viewModel.rows(for: .expired).first?.status, .expired)
        XCTAssertEqual(
            viewModel.rows(for: .expired).first.map { ConnectionRow.actions(for: $0.status).contains(.disconnect) }, true,
            "its keys are still on")
    }

    /// A row that turns Refused or Disconnected while its sheet asks about
    /// a disconnect no longer offers one: neither the question nor its
    /// confirmation runs it, and the sheet says why.
    /// The sheet shows a connection's details while what is left of its
    /// budgets is still read, then adds the funding lines when they come.
    func testTheSheetShowsItsDetailsBeforeTheFundingReadEnds() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.funding = .read([KeyFunding(isProfileKey: false, totalBudget: 1000, remaining: 400)])
        spy.fundingDelay = 400_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownDetails != nil }
        XCTAssertNil(viewModel.shownFundingLines, "the details do not wait for the budgets")
        await waitUntil { viewModel.shownFundingLines != nil }
        XCTAssertEqual(viewModel.shownFundingLines?.count, 1)

        spy.funding = .failed
        spy.fundingDelay = 0
        viewModel.hideConnection()
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownFundingFailed }
        XCTAssertNil(viewModel.shownFundingLines)
    }

    /// A refresh whose funding read ends with nothing to read (no key gives
    /// the app access any more, or no identity read) clears the lines and
    /// any failure the earlier read showed.
    func testAFundingRefreshWithNothingToReadClearsTheLines() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.funding = .read([KeyFunding(isProfileKey: false, totalBudget: 1000, remaining: 400)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownFundingLines != nil }

        spy.funding = .notRead
        // The same app and status, published again: the sheet reads anew.
        spy.sendRows([DAppConnection(
            id: "app", name: "app", url: "app.app", status: .active, updatedAt: Date(timeIntervalSince1970: 20))])
        await waitUntil { viewModel.shownFundingLines == nil }
        XCTAssertFalse(viewModel.shownFundingFailed)
    }

    /// A refresh of a sheet's details that fails keeps the details shown
    /// and says they could not be read again.
    func testARefreshThatFailsKeepsTheDetailsAndSaysSo() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownDetails != nil }
        XCTAssertFalse(viewModel.shownDetailsFailed)

        spy.failsDetails = true
        // The same app and status, published again: the sheet reads anew.
        spy.sendRows([DAppConnection(
            id: "app", name: "app", url: "app.app", status: .active, updatedAt: Date(timeIntervalSince1970: 20))])
        await waitUntil { viewModel.shownDetailsFailed }
        XCTAssertEqual(viewModel.shownDetails?.username, "bob", "the details already read stay")
    }

    func testAConfirmedDisconnectDoesNotRunOnceTheRowNoLongerOffersOne() async throws {
        for status in [ConnectionStatus.refused, .disconnected] {
            let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
            spy.disconnectSucceeds = true
            let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
            await waitUntil { !viewModel.connections.isEmpty }
            viewModel.showConnection(viewModel.rows(for: .active)[0])
            XCTAssertTrue(viewModel.disconnectQuestion(), "\(status)")

            spy.sendRows([Self.row("app", status)])
            await waitUntil { viewModel.shownConnection?.status == status }
            XCTAssertFalse(viewModel.disconnectQuestion(), "\(status)")
            XCTAssertNotNil(viewModel.connectionSheetMessage, "\(status)")
            viewModel.connectionSheetMessage = nil

            viewModel.disconnectShown()
            XCTAssertFalse(viewModel.isDisconnecting, "\(status)")
            XCTAssertNotNil(viewModel.connectionSheetMessage, "\(status)")
            try? await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(viewModel.connections.map(\.id), ["app"], "nothing was disconnected: \(status)")
        }
    }

    func testTheSheetListsWhatIsLeftOfEachKey() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)], history: [])
        spy.details = ConnectionDetails(
            appId: "app", identityId: "identity", username: nil, basis: Self.sheetBasis(revision: 1),
            connectedAt: Date(timeIntervalSince1970: 1_000))
        spy.funding = .read([
            KeyFunding(isProfileKey: false, totalBudget: 50_000_000_000, remaining: 20_000_000_000),
            KeyFunding(isProfileKey: true, totalBudget: 200_000_000, remaining: nil),
            KeyFunding(isProfileKey: false, totalBudget: nil, remaining: nil),
        ])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownFundingLines != nil }
        let lines = viewModel.shownFundingLines
        XCTAssertEqual(lines?.map(\.title), ["App key", "DashPay profile key", "App key"])
        let dash: (UInt64) -> String = PlatformCreditsFormatter.dashString
        XCTAssertEqual(lines?[0].value, "\(dash(20_000_000_000)) left of \(dash(50_000_000_000))")
        XCTAssertEqual(lines?[1].value, "Maximum of \(dash(200_000_000))", "Platform did not say what is left")
        XCTAssertEqual(lines?[2].value, "No limit")
        XCTAssertEqual(viewModel.shownConnectedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(spy.fundingBases, [Self.sheetBasis(revision: 1)], "read for the read the details were told from")
    }

    /// A refresh told from another read of the identity drops the funding
    /// lines of the earlier one, and shows those read for its own.
    func testARefreshFromAnotherReadDoesNotKeepTheEarlierFundingLines() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.details = ConnectionDetails(
            appId: "app", identityId: "identity", username: nil, basis: Self.sheetBasis(revision: 1))
        spy.funding = .read([KeyFunding(isProfileKey: false, totalBudget: 1000, remaining: 400)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownFundingLines != nil }

        spy.details = ConnectionDetails(
            appId: "app", identityId: "identity", username: nil, basis: Self.sheetBasis(revision: 2))
        spy.funding = .read([KeyFunding(isProfileKey: false, totalBudget: 5000, remaining: 4000)])
        spy.fundingDelay = 300_000_000
        spy.sendRows([Self.row("app", .active)])
        await waitUntil { viewModel.shownDetails?.basis == Self.sheetBasis(revision: 2) }
        XCTAssertNil(viewModel.shownDetails?.keyFunding, "the lines told of the earlier read")
        await waitUntil { viewModel.shownDetails?.keyFunding != nil }
        XCTAssertEqual(viewModel.shownDetails?.keyFunding?.first?.totalBudget, 5000)
    }

    /// An Expired row's sheet reads the funding of the connection it
    /// follows, and shows it beside the details of the whole read.
    func testAnExpiredSheetReadsTheFundingOfTheConnectionItFollows() async {
        let held = Self.sheetBasis(revision: 1)
        let intent = AppConnect.ConnectionIntent(
            id: UUID(), identityId: held.snapshot.identityId, appId: Data(repeating: 1, count: 32), appLabel: "App",
            appUrl: "", requestHash: Data(repeating: 0xEE, count: 20), connectionId: nil, keys: [],
            sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(
                appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: nil, responseRemoved: true, createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
        let basis = ConnectionBasis(
            snapshot: held.snapshot, intents: [intent], followedIntentIds: [], unrecorded: held.unrecorded,
            administeredGroups: [])
        XCTAssertNotEqual(basis.shown(as: .expired), basis)
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .expired)])
        spy.details = ConnectionDetails(appId: "app", identityId: "identity", username: nil, basis: basis)
        spy.funding = .read([KeyFunding(isProfileKey: false, totalBudget: 1000, remaining: 400)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .expired)[0])
        await waitUntil { viewModel.shownFundingLines != nil }
        XCTAssertEqual(spy.fundingBases, [basis.shown(as: .expired)], "the followed connection's keys only")
    }

    /// A read of the identity with one app key, at `revision`.
    nonisolated static func sheetBasis(revision: UInt64) -> ConnectionBasis {
        let key = AppConnect.PlatformKey(
            id: 10, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: 3, count: 20), readOnly: false, bound: .singleContract(Data(repeating: 1, count: 32)),
            boundKnown: true, totalBudget: revision == 1 ? 1000 : 5000, expiresAt: 1_900_000_000_000, disabledAt: nil)
        return ConnectionBasis(
            snapshot: AppConnect.IdentitySnapshot(
                identityId: Data(repeating: 2, count: 32), revision: revision, keys: [key],
                platformTime: 1_800_000_000_000),
            intents: [], followedIntentIds: [], unrecorded: [key], administeredGroups: [])
    }

    func testADetailsReadFromBeforeTheSheetOpenedAgainIsNotShown() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.details = ConnectionDetails(appId: "app", identityId: "identity", username: "before")
        spy.detailsDelay = 200_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        // The first read has its answer ("before", slow) before the sheet
        // closes; it ends after the second one.
        await waitUntil { spy.detailReads == 1 }
        viewModel.hideConnection()

        spy.details = ConnectionDetails(appId: "app", identityId: "identity", username: "after")
        spy.detailsDelay = 0
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownDetails != nil }
        XCTAssertEqual(viewModel.shownDetails?.username, "after")
        // The first read ends meanwhile.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(viewModel.shownDetails?.username, "after", "the earlier read, ending later, does not replace it")
    }

    func testTheSheetReadsItsDetailsAgainWhenTheRowsArePublishedUnchanged() async {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        spy.details = ConnectionDetails(appId: "app", identityId: "identity", username: "before")
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        await waitUntil { viewModel.shownDetails?.username == "before" }

        spy.details = ConnectionDetails(appId: "app", identityId: "identity", username: "renewed")
        spy.sendRows([Self.row("app", .active)])
        await waitUntil { viewModel.shownDetails?.username == "renewed" }
        XCTAssertEqual(viewModel.shownDetails?.username, "renewed", "another grant of the same app, same status")
    }

    func testAnOldDismissalTimeoutDoesNotCloseALaterSheet() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.row("app", .active)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0])
        let closing = Task { await viewModel.closeConnectionSheet() }
        await waitUntil { viewModel.shownConnection == nil }
        viewModel.connectionSheetDismissed()
        await closing.value

        viewModel.showConnection(viewModel.rows(for: .active)[0])
        // The first close's fallback would have fired by now.
        try await Task.sleep(nanoseconds: 1_200_000_000)
        XCTAssertTrue(viewModel.isConnectionSheetOnScreen, "the later sheet is still up")
    }

    func testAnotherWalletsRowOfTheShownAppClosesItsSheet() async {
        var walletA = Self.row("app", .active)
        walletA.scope = "a"
        var walletB = walletA
        walletB.scope = "b"
        let spy = ConnectionStatusSpy(rows: [walletA])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        viewModel.showConnection(viewModel.rows(for: .active)[0], asksToDisconnect: true)

        spy.sendRows([walletB])
        await waitUntil { viewModel.shownConnection == nil }
        XCTAssertNil(viewModel.shownConnection, "the sheet, and its question, were about the other wallet's row")
        XCTAssertFalse(viewModel.takeDisconnectQuestion())
    }

    func testAnotherWalletsDisconnectedAppOfTheShownAppClosesItsSheet() async {
        let entry = DisconnectedConnection(
            id: "app", name: "App", url: "app.example", identityId: nil, username: nil,
            disconnectedAt: Date(timeIntervalSince1970: 50), access: nil)
        let spy = ConnectionStatusSpy(rows: [])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        spy.sendWallet("a", rows: [], history: [entry])
        await waitUntil { !viewModel.rows(for: .disconnected).isEmpty }
        viewModel.showConnection(viewModel.rows(for: .disconnected)[0])
        XCTAssertNotNil(viewModel.shownConnection)

        spy.sendWallet("b", rows: [], history: [entry])
        await waitUntil { viewModel.shownConnection == nil }
        XCTAssertNil(viewModel.shownConnection, "the sheet was about the other wallet's disconnected app")
        XCTAssertEqual(viewModel.rows(for: .disconnected).first?.scope, "b")
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

/// A data source with fixed rows and history.
private final class ConnectionStatusSpy: DashConnectDataSource {
    private let lock = NSLock()
    private let published: CurrentValueSubject<DashConnectListing, Never>
    private var history: [DisconnectedConnection]
    /// The scope of the rows sent last; kept while none is sent.
    private var scope: String?
    private var storedDetailReads = 0
    /// A disconnect succeeds: the row goes and the app is in the history.
    var disconnectSucceeds = false
    /// What a disconnect that succeeds answers.
    var disconnectResult = DashConnectDisconnectResult()
    /// How long a disconnect takes, in nanoseconds.
    var disconnectDelay: UInt64 = 0
    /// How long a details read takes, in nanoseconds.
    var detailsDelay: UInt64 = 0
    /// What the details read answers; a fixed connection on `identity` when
    /// unset.
    var details: ConnectionDetails?
    /// Reads of the details fail, as when the identity cannot be read.
    var failsDetails = false
    /// What the funding read answers, and how long it takes.
    var funding: ConnectionFundingRead = .notRead
    var fundingDelay: UInt64 = 0
    private var storedFundingBases: [ConnectionBasis] = []
    /// The bases funding was read for, in order.
    var fundingBases: [ConnectionBasis] { lock.withLock { storedFundingBases } }
    private var storedDisconnectFailure: Error?
    /// Thrown by every disconnect while set, before anything runs.
    var disconnectFailure: Error? {
        get { lock.withLock { storedDisconnectFailure } }
        set { lock.withLock { storedDisconnectFailure = newValue } }
    }

    init(rows: [DAppConnection], history: [DisconnectedConnection] = []) {
        scope = rows.first?.scope
        published = CurrentValueSubject(DashConnectListing(scope: scope, rows: rows, disconnected: history))
        self.history = history
    }

    private var rows: [DAppConnection] { published.value.rows }

    var detailReads: Int { lock.withLock { storedDetailReads } }

    var listing: AnyPublisher<DashConnectListing, Never> { published.eraseToAnyPublisher() }

    func connectionDetails(id: String, scope: String?) async -> ConnectionDetails? {
        // What the read answers, and how long it takes, as they were when it
        // started.
        let (answer, delay, fails) = lock.withLock {
            storedDetailReads += 1
            return (details, detailsDelay, failsDetails)
        }
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        if fails { return nil }
        return answer ?? ConnectionDetails(
            appId: id, identityId: "identity", username: "bob",
            basis: ConnectionsViewModelStatusTests.sheetBasis(revision: 1))
    }

    func connectionFunding(for basis: ConnectionBasis, scope: String?) async -> ConnectionFundingRead {
        let (answer, delay) = lock.withLock {
            storedFundingBases.append(basis)
            return (funding, fundingDelay)
        }
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        return answer
    }

    func sendRows(_ value: [DAppConnection]) {
        let history = lock.withLock { () -> [DisconnectedConnection] in
            if let rowScope = value.first?.scope { scope = rowScope }
            return self.history
        }
        published.send(DashConnectListing(scope: scope, rows: value, disconnected: history))
    }

    /// Another wallet's list: `rows` and `history` under `scope`.
    func sendWallet(_ scope: String, rows: [DAppConnection], history: [DisconnectedConnection]) {
        lock.withLock {
            self.scope = scope
            self.history = history
        }
        published.send(DashConnectListing(scope: scope, rows: rows, disconnected: history))
    }

    func parseQR(_ content: String) async throws -> DashKeyRequest { throw PurchaseSpyError.unsupported }
    func makeConnectionRequest(from loginRequest: DashKeyRequest) async -> ConnectionRequest {
        ConnectionRequest(loginRequest: loginRequest)
    }
    func approveLogin(_ request: DashKeyRequest, consent: ConnectionRequest) async throws -> DAppConnection {
        throw PurchaseSpyError.unsupported
    }
    func disconnect(id: String, scope: String?) async throws -> DashConnectDisconnectResult {
        let failure = lock.withLock { storedDisconnectFailure }
        if disconnectDelay > 0 { try? await Task.sleep(nanoseconds: disconnectDelay) }
        if let failure { throw failure }
        guard disconnectSucceeds, let row = rows.first(where: { $0.id == id }) else {
            throw PurchaseSpyError.unsupported
        }
        lock.withLock {
            history += [DisconnectedConnection(
                id: id, name: row.name, url: row.url, identityId: "identity", username: nil,
                disconnectedAt: Date(timeIntervalSince1970: 50), access: nil)]
        }
        sendRows(rows.filter { $0.id != id })
        return disconnectResult
    }
    func remove(id: String, scope: String?) async {}
}

/// The URLs a view model asked to open, in order.
/// A v2 request's sheet.
private func appConnectConsent(_ loginRequest: DashKeyRequest) -> ConnectionRequest {
    let plan = AppConnect.GrantPlan(
        appId: loginRequest.contractId, appEphemeralPubKeyHash: Data(repeating: 0x01, count: 20), auth: [],
        encryption: [], connectionId: nil, identityHint: nil, createdAt: 0)
    var request = ConnectionRequest(loginRequest: loginRequest)
    request.login = .appConnect(plan)
    return request
}

@MainActor
private final class OpenedURLs {
    var urls: [URL] = []
}

private enum PurchaseSpyError: LocalizedError {
    case refused
    case unsupported

    var errorDescription: String? {
        switch self {
        case .refused:
            return "spy refused"
        case .unsupported:
            return "not part of the purchase approval flow"
        }
    }
}

final class AppConnectLoginTests: XCTestCase {
    func testResponseLookupQueriesTheIndexInOrderWithBase64Hash() throws {
        let hash = Data(repeating: 0xAB, count: 20)
        let owner = Data(repeating: 0x01, count: 32)

        let clause = AppConnect.responseLookupWhereClause(appEphemeralPubKeyHash: hash, ownerIdentityId: owner)

        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(clause.utf8)) as? [[String]])
        XCTAssertEqual(parsed, [
            ["appEphemeralPubKeyHash", "==", hash.base64EncodedString()],
            ["$ownerId", "==", owner.toBase58String()],
        ])
    }

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "AppConnectLoginTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testOneQrLoginStartsAtProtocolVersion14() {
        XCTAssertFalse(AppConnect.isAvailable(protocolVersion: 13))
        XCTAssertTrue(AppConnect.isAvailable(protocolVersion: 14))
        XCTAssertTrue(AppConnect.isAvailable(protocolVersion: 15))
    }

    func testOnlyAWholeSingleContractBoundNamesTheApp() {
        let app = Data(repeating: 0xA1, count: 32)
        XCTAssertEqual(AppConnect.singleContractId(boundsKind: 1, boundIds: [app]), app)
        XCTAssertNil(AppConnect.singleContractId(boundsKind: 0, boundIds: nil))
        XCTAssertNil(AppConnect.singleContractId(boundsKind: 2, boundIds: [app]))
        XCTAssertNil(AppConnect.singleContractId(boundsKind: 3, boundIds: [app]))
        XCTAssertNil(AppConnect.singleContractId(boundsKind: 1, boundIds: []))
        XCTAssertNil(AppConnect.singleContractId(boundsKind: 1, boundIds: [Data([1, 2])]))

        for kind in [0, 2, 3] {
            XCTAssertTrue(AppConnect.isReadableBound(boundsKind: kind, boundIds: kind == 0 ? nil : [app]))
        }
        XCTAssertTrue(AppConnect.isReadableBound(boundsKind: 1, boundIds: [app]))
        XCTAssertFalse(AppConnect.isReadableBound(boundsKind: 1, boundIds: [Data([1, 2])]))
        XCTAssertFalse(AppConnect.isReadableBound(boundsKind: 1, boundIds: nil))
        XCTAssertFalse(AppConnect.isReadableBound(boundsKind: 4, boundIds: [app]))
    }

    func testPropertiesJsonHoldsExactlyTheThreeContractFields() throws {
        let values = AppConnect.ResponseValues(
            appEphemeralPubKeyHash: "aa", walletEphemeralPubKey: "bb", encryptedPayload: "cc")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try values.propertiesJSON().utf8)) as? [String: String])
        XCTAssertEqual(object, [
            "appEphemeralPubKeyHash": "aa",
            "walletEphemeralPubKey": "bb",
            "encryptedPayload": "cc",
        ])
    }

    func testResponseValuesAreReadBackFromNumbersBase64AndHex() {
        let hash = Data(repeating: 0xAB, count: 20)
        let walletKey = Data([0x02] + [UInt8](repeating: 0x11, count: 32))
        let payload = Data(repeating: 0x22, count: 60)
        let expected = AppConnect.ResponseValues(
            appEphemeralPubKeyHash: hash.toHexString(),
            walletEphemeralPubKey: walletKey.toHexString(),
            encryptedPayload: payload.toHexString())
        let encodings: [(Data) -> Any] = [
            { $0.map(Int.init) }, { $0.base64EncodedString() }, { $0.toHexString() },
        ]
        for encode in encodings {
            let document: [String: Any] = [
                "$id": "id",
                "appEphemeralPubKeyHash": encode(hash),
                "walletEphemeralPubKey": encode(walletKey),
                "encryptedPayload": encode(payload),
            ]
            XCTAssertEqual(
                AppConnect.responseValues(fromDocument: document, appEphemeralPubKeyHash: hash), expected)
            XCTAssertNil(
                AppConnect.responseValues(
                    fromDocument: document, appEphemeralPubKeyHash: Data(repeating: 0xCD, count: 20)))
        }
        XCTAssertNil(AppConnect.responseValues(fromDocument: ["$id": "id"], appEphemeralPubKeyHash: hash))
    }

    func testDisconnectOfARowFromAnotherWalletIsRefusedAndTheListMovesToTheActiveWallet() async {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row])
        let shown = Self.shownRows(dataSource)
        let other = Self.row(id: "7UaqHGBJBbRLJ4fUWS45cnud8PPUugJWoGTt1SKwHJ2P", status: .confirming)
        active.idHex = "wallet-b"
        connections.save([other])

        await Self.expectWalletChanged { try await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope) }

        XCTAssertEqual(Self.shownRows(dataSource).map(\.id), [other.id], "the list shows the wallet that is active")
        XCTAssertEqual(connections.load(), [other])
        active.idHex = "wallet-a"
        XCTAssertEqual(connections.load(), [row], "the other wallet's row is untouched")
    }

    func testDisconnectIsRefusedWhenTheNewlyActiveWalletHasARowForTheSameApp() async {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row])
        let shown = Self.shownRows(dataSource)
        active.idHex = "wallet-b"
        connections.save([row])

        await Self.expectWalletChanged { try await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope) }

        XCTAssertEqual(connections.load().map(\.status), [.active])
    }

    func testDisconnectFromAnOldListIsRefusedAfterTheListAlreadyMovedToTheNewWallet() async throws {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let center = NotificationCenter()
        let (dataSource, connections) = makeScopedDataSource(
            active: active, rows: [row], notificationCenter: center)
        // What the screen still holds when the tap lands.
        let shown = Self.shownRows(dataSource)
        active.idHex = "wallet-b"
        connections.save([row])
        let moved = expectation(description: "the active wallet's rows are published")
        moved.assertForOverFulfill = false
        let subscription = dataSource.connections.sink { rows in
            if rows.first?.scope != nil, rows.first?.scope != shown[0].scope { moved.fulfill() }
        }
        defer { subscription.cancel() }
        center.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await fulfillment(of: [moved], timeout: 2)

        await Self.expectWalletChanged { try await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope) }
        await dataSource.remove(id: shown[0].id, scope: shown[0].scope)

        XCTAssertEqual(connections.load(), [row], "the new wallet's row for the same app is untouched")
        // The row the new list shows is this wallet's own.
        let current = Self.shownRows(dataSource)
        await Self.expectNotWalletChanged {
            try await dataSource.disconnect(id: current[0].id, scope: current[0].scope)
        }
    }

    func testRemoveDoesNothingForARowPublishedForAnotherWallet() async {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row])
        let shown = Self.shownRows(dataSource)
        active.idHex = "wallet-b"
        connections.save([row])

        await dataSource.remove(id: shown[0].id, scope: shown[0].scope)
        XCTAssertEqual(connections.load(), [row])

        let current = Self.shownRows(dataSource)
        await dataSource.remove(id: current[0].id, scope: current[0].scope)
        XCTAssertEqual(connections.load(), [], "the list is this wallet's now")
    }

    func testARowShownForADevnetAtOtherNodesIsNotActedOnUnderTheSameName() async throws {
        let active = ActiveWallet("wallet-a")
        let endpoint = Endpoint("https://quorums.one.example")
        let center = NotificationCenter()
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(
            active: active, rows: [row], notificationCenter: center, endpoint: endpoint)
        let shown = Self.shownRows(dataSource)

        // The same wallet and devnet name, pointed at other nodes.
        endpoint.url = "https://quorums.two.example"

        await Self.expectWalletChanged { try await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope) }
        XCTAssertEqual(connections.load().map(\.status), [.active])
        let current = Self.shownRows(dataSource)
        XCTAssertNotEqual(current[0].scope, shown[0].scope)
        await Self.expectNotWalletChanged {
            try await dataSource.disconnect(id: current[0].id, scope: current[0].scope)
        }
    }

    func testARowWithNoScopeIsNotActedOn() async {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row])

        await Self.expectWalletChanged { try await dataSource.disconnect(id: row.id, scope: nil) }
        await dataSource.remove(id: row.id, scope: nil)

        XCTAssertEqual(connections.load(), [row])
    }

    func testTheListMovesToTheActiveWalletWhenTheWalletChangeIsAnnounced() async {
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let center = NotificationCenter()
        let (dataSource, connections) = makeScopedDataSource(
            active: active, rows: [row], notificationCenter: center)
        let other = Self.row(id: "7UaqHGBJBbRLJ4fUWS45cnud8PPUugJWoGTt1SKwHJ2P", status: .confirming)
        active.idHex = "wallet-b"
        connections.save([other])
        let moved = expectation(description: "the active wallet's rows are published")
        let subscription = dataSource.connections.sink { rows in
            if rows.map(\.id) == [other.id] { moved.fulfill() }
        }
        defer { subscription.cancel() }

        center.post(
            name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)

        await fulfillment(of: [moved], timeout: 2)
    }

    /// The listing names the active wallet's scope and puts its Disconnected
    /// rows on the Disconnected tab, read off the intents the disconnect marked.
    func testTheListingSplitsTheActiveWalletsRowsFromItsDisconnectedApps() {
        let active = ActiveWallet("wallet-a")
        let connected = Self.row(id: "7UaqHGBJBbRLJ4fUWS45cnud8PPUugJWoGTt1SKwHJ2P", status: .active)
        let (_, connections) = makeScopedDataSource(active: active)
        saveDisconnected(in: connections, at: Date(timeIntervalSince1970: 40), keeping: [connected])

        let listing = Self.listing(of: makeScopedDataSource(active: active, rows: connections.load()).0)

        XCTAssertNotNil(listing.scope)
        XCTAssertEqual(listing.rows.first?.scope, listing.scope)
        XCTAssertEqual(listing.rows.map(\.id), [connected.id])
        XCTAssertEqual(listing.disconnected.map(\.id), [Self.app.toBase58String()])
        XCTAssertEqual(listing.disconnected.first?.disconnectedAt, Date(timeIntervalSince1970: 40))
    }

    /// A disconnect saved by another data source over the same wallet moves
    /// the app off the rows and onto the Disconnected tab in one listing.
    func testADisconnectSavedElsewherePublishesTheRowsGoneAndTheDisconnectedAppTogether() async {
        let active = ActiveWallet("wallet-a")
        let center = NotificationCenter()
        let appId = Self.app.toBase58String()
        let (dataSource, connections) = makeScopedDataSource(
            active: active, rows: [Self.row(id: appId, status: .active)], notificationCenter: center)
        var published: [DashConnectListing] = []
        let moved = expectation(description: "the disconnected app is published")
        moved.assertForOverFulfill = false
        let subscription = dataSource.listing.sink { listing in
            published.append(listing)
            if !listing.disconnected.isEmpty { moved.fulfill() }
        }
        defer { subscription.cancel() }

        saveDisconnected(in: connections, at: Date(timeIntervalSince1970: 40))

        await fulfillment(of: [moved], timeout: 2)
        let after = published.first { !$0.disconnected.isEmpty }
        XCTAssertEqual(after?.rows, [], "the row left in the same listing")
        XCTAssertEqual(after?.disconnected.map(\.id), [appId])
        XCTAssertFalse(
            published.contains { listing in !listing.rows.contains { $0.id == appId } && listing.disconnected.isEmpty },
            "no listing showed the app in neither tab")
    }

    /// A switch to a wallet whose only connection is a disconnected app moves
    /// the listing to that wallet: no rows, its disconnected app, its scope.
    func testAWalletSwitchToAWalletWithOnlyADisconnectedAppMovesTheListing() async {
        let active = ActiveWallet("wallet-a")
        let center = NotificationCenter()
        let (dataSource, connections) = makeScopedDataSource(
            active: active, rows: [Self.row(id: "7UaqHGBJBbRLJ4fUWS45cnud8PPUugJWoGTt1SKwHJ2P", status: .active)],
            notificationCenter: center)
        let before = Self.listing(of: dataSource)
        active.idHex = "wallet-b"
        saveDisconnected(in: connections, at: Date(timeIntervalSince1970: 40))
        let moved = expectation(description: "wallet b's listing is published")
        moved.assertForOverFulfill = false
        var after: DashConnectListing?
        let subscription = dataSource.listing.sink { listing in
            if listing.scope != before.scope, !listing.disconnected.isEmpty {
                after = listing
                moved.fulfill()
            }
        }
        defer { subscription.cancel() }

        center.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)

        await fulfillment(of: [moved], timeout: 2)
        XCTAssertEqual(after?.rows, [])
        XCTAssertEqual(after?.disconnected.map(\.id), [Self.app.toBase58String()])
        XCTAssertNotNil(after?.scope)
    }

    /// Saves, for the wallet `connections` is on now, `Self.app` disconnected
    /// at `date` as a disconnect does: its marked intent first, then its
    /// Disconnected row, with `keeping` rows next to it.
    private func saveDisconnected(
        in connections: UserDefaultsDashConnectStore, at date: Date, keeping: [DAppConnection] = []
    ) {
        var intent = AppConnect.ConnectionIntent(
            id: UUID(), identityId: Data(repeating: 0x01, count: 32), appId: Self.app, appLabel: "Yappr",
            appUrl: "yap.pr", requestHash: Data(repeating: 0xEE, count: 20),
            connectionId: nil, keys: [], sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: nil, responseRemoved: true, createdAt: Date(timeIntervalSince1970: 10), closedAt: date)
        intent.disconnectedAt = date
        UserDefaultsAppConnectIntentStore(defaults: defaults, scope: .connections(connections)).save([intent])
        connections.save(keeping + [Self.row(id: Self.app.toBase58String(), status: .disconnected)])
    }

    /// The listing the data source publishes right now.
    private static func listing(of dataSource: PlatformDashConnectDataSource) -> DashConnectListing {
        var listing = DashConnectListing(scope: nil, rows: [], disconnected: [])
        let subscription = dataSource.listing.sink { listing = $0 }
        subscription.cancel()
        return listing
    }

    func testOperationsForOneWalletRunOneAtATimeInArrivalOrder() async {
        let gate = DashConnectOperationGate()
        let log = OperationLog()
        let firstStarted = expectation(description: "the first operation is running")
        let secondWaits = expectation(description: "the second operation waits")
        let thirdWaits = expectation(description: "the third operation waits")
        let release = AsyncStream<Void>.makeStream()

        let first = Task {
            await gate.run(for: "wallet-a") {
                await log.add("first starts")
                firstStarted.fulfill()
                for await _ in release.stream { break }
                await log.add("first ends")
            }
        }
        await fulfillment(of: [firstStarted], timeout: 2)
        let second = Task {
            await gate.run(for: "wallet-a", onWait: { secondWaits.fulfill() }) { await log.add("second runs") }
        }
        await fulfillment(of: [secondWaits], timeout: 2)
        let third = Task {
            await gate.run(for: "wallet-a", onWait: { thirdWaits.fulfill() }) { await log.add("third runs") }
        }
        await fulfillment(of: [thirdWaits], timeout: 2)
        // Another wallet does not wait for this one.
        await gate.run(for: "wallet-b") { await log.add("other wallet runs") }
        release.continuation.yield()
        await first.value
        await second.value
        await third.value

        let entries = await log.entries
        XCTAssertEqual(
            entries, ["first starts", "other wallet runs", "first ends", "second runs", "third runs"])
    }

    func testADisconnectWaitsForAnOperationAnotherDataSourceIsRunning() async throws {
        let gate = DashConnectOperationGate()
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row], operationGate: gate)
        let shown = Self.shownRows(dataSource)
        let otherStarted = expectation(description: "the other operation is running")
        let release = AsyncStream<Void>.makeStream()
        // What another data source of the same wallet would be doing.
        let other = Task {
            await gate.run(for: "wallet-a") {
                otherStarted.fulfill()
                for await _ in release.stream { break }
                // It wrote a row of its own meanwhile.
                connections.save([row, Self.row(id: "7UaqHGBJBbRLJ4fUWS45cnud8PPUugJWoGTt1SKwHJ2P", status: .active)])
            }
        }
        await fulfillment(of: [otherStarted], timeout: 2)

        // With no wallet to sign, the disconnect fails once its turn comes;
        // when it ends is what is checked.
        let log = OperationLog()
        let disconnect = Task {
            _ = try? await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope)
            await log.add("disconnect ended")
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        let ended = await log.entries
        XCTAssertEqual(ended, [], "the disconnect waits for the other operation")

        release.continuation.yield()
        await other.value
        await disconnect.value

        let entries = await log.entries
        XCTAssertEqual(entries, ["disconnect ended"])
        XCTAssertEqual(connections.load().count, 2, "the row the other operation wrote is kept")
    }

    func testAnOperationDoesNotStartForAWalletThatIsNoLongerActiveWhenItsTurnComes() async {
        let gate = DashConnectOperationGate()
        let active = ActiveWallet("wallet-a")
        let row = Self.row(status: .active)
        let (dataSource, connections) = makeScopedDataSource(active: active, rows: [row], operationGate: gate)
        let shown = Self.shownRows(dataSource)
        let otherStarted = expectation(description: "the other operation is running")
        let release = AsyncStream<Void>.makeStream()
        let other = Task {
            await gate.run(for: "wallet-a") {
                otherStarted.fulfill()
                for await _ in release.stream { break }
            }
        }
        await fulfillment(of: [otherStarted], timeout: 2)

        let disconnect = Task {
            await Self.expectWalletChanged { try await dataSource.disconnect(id: shown[0].id, scope: shown[0].scope) }
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        active.idHex = "wallet-b"
        release.continuation.yield()
        await other.value
        await disconnect.value

        active.idHex = "wallet-a"
        XCTAssertEqual(connections.load(), [row])
    }

    func testAFailedOperationHandsTheTurnOn() async {
        let gate = DashConnectOperationGate()

        do {
            try await gate.run(for: "wallet-a") { throw DashConnectPlatformError.noWallet }
            XCTFail("the failure was swallowed")
        } catch {}
        let ran = await gate.run(for: "wallet-a") { true }

        XCTAssertTrue(ran)
    }

    private actor OperationLog {
        private(set) var entries: [String] = []
        func add(_ entry: String) { entries.append(entry) }
    }

    func testAnApprovalIsForTheIdentityWalletAndNetworkItsRequestWasResolvedFor() {
        let request = ConnectionRequest(
            loginRequest: MockDashConnectDataSource.sampleLoginRequest,
            appLabel: "App",
            appUrl: "",
            walletUsername: nil,
            walletIdentityId: "identity-a",
            existingConnection: nil,
            login: .appConnect(.sample),
            scope: "wallet-a devnet-one")

        XCTAssertTrue(request.wasResolved(forIdentityId: "identity-a", scope: "wallet-a devnet-one"))
        XCTAssertFalse(request.wasResolved(forIdentityId: "identity-b", scope: "wallet-a devnet-one"))
        XCTAssertFalse(
            request.wasResolved(forIdentityId: "identity-a", scope: "wallet-a devnet-two"),
            "the same wallet and identity on another devnet")
        // A request that was not resolved against a wallet approves nothing.
        var unscoped = request
        unscoped.scope = nil
        XCTAssertFalse(unscoped.wasResolved(forIdentityId: "identity-a", scope: "wallet-a devnet-one"))
    }

    func testDisconnectWithNoActiveWalletIsRefused() async {
        let active = ActiveWallet(nil)
        let (dataSource, _) = makeScopedDataSource(active: active)

        do {
            try await dataSource.disconnect(id: Self.row(status: .active).id, scope: nil)
            XCTFail("disconnected with no wallet")
        } catch {
            guard case DashConnectPlatformError.noWallet = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    /// The rows the data source publishes right now.
    private static func shownRows(_ dataSource: PlatformDashConnectDataSource) -> [DAppConnection] {
        var rows: [DAppConnection] = []
        let subscription = dataSource.connections.sink { rows = $0 }
        subscription.cancel()
        return rows
    }

    /// The operation is not refused for being another wallet's; it may
    /// still fail further on, with no wallet to sign in tests.
    private static func expectNotWalletChanged(
        _ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            try await operation()
        } catch DashConnectPlatformError.walletChanged {
            XCTFail("refused as another wallet's", file: file, line: line)
        } catch {}
    }

    private static func expectWalletChanged(
        _ action: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await action()
            XCTFail("a row of a wallet that is no longer active was acted on", file: file, line: line)
        } catch {
            guard case DashConnectPlatformError.walletChanged = error else {
                return XCTFail("unexpected error: \(error)", file: file, line: line)
            }
        }
    }

    private final class ActiveWallet {
        var idHex: String?
        init(_ idHex: String?) { self.idHex = idHex }
    }

    private final class Endpoint {
        var url: String?
        init(_ url: String?) { self.url = url }
    }

    /// `rows` are the active wallet's, stored before the data source loads
    /// its list.
    private func makeScopedDataSource(
        active: ActiveWallet,
        rows: [DAppConnection] = [],
        notificationCenter: NotificationCenter = NotificationCenter(),
        operationGate: DashConnectOperationGate = DashConnectOperationGate(),
        endpoint: Endpoint = Endpoint(nil)
    ) -> (PlatformDashConnectDataSource, UserDefaultsDashConnectStore) {
        let connections = UserDefaultsDashConnectStore(
            defaults: defaults,
            network: .testnet,
            walletIdHexProvider: { active.idHex },
            devnetNameProvider: { nil },
            notificationCenter: notificationCenter
        )
        connections.save(rows)
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: connections,
            intentStore: UserDefaultsAppConnectIntentStore(defaults: defaults, scope: .connections(connections)),
            activeWalletIdHex: { active.idHex },
            networkEndpoint: { endpoint.url },
            notificationCenter: notificationCenter,
            operationGate: operationGate,
            defaults: defaults
        )
        return (dataSource, connections)
    }

    /// What an earlier build noted about kept shared profile keys is removed
    /// once, when the data source starts; nothing else in the defaults is
    /// touched, and a later start scans nothing.
    func testKeptSharedProfileKeysAreRemovedWhenTheDataSourceStarts() {
        defaults.set([4, 7], forKey: "DashConnect.keptSharedProfileKeys wallet-a t identity-a")
        defaults.set([9], forKey: "DashConnect.keptSharedProfileKeys wallet-b t identity-b")
        defaults.set("x", forKey: "DashConnect.other")

        _ = makeScopedDataSource(active: ActiveWallet("wallet-a"))

        XCTAssertNil(defaults.object(forKey: "DashConnect.keptSharedProfileKeys wallet-a t identity-a"))
        XCTAssertNil(defaults.object(forKey: "DashConnect.keptSharedProfileKeys wallet-b t identity-b"))
        XCTAssertEqual(defaults.string(forKey: "DashConnect.other"), "x")
        XCTAssertTrue(defaults.bool(forKey: PlatformDashConnectDataSource.keptSharedProfileKeysRemovedKey))

        defaults.set([5], forKey: "DashConnect.keptSharedProfileKeys wallet-c t identity-c")
        _ = makeScopedDataSource(active: ActiveWallet("wallet-a"))
        XCTAssertNotNil(
            defaults.object(forKey: "DashConnect.keptSharedProfileKeys wallet-c t identity-c"), "it runs once")
    }

    private static func row(
        id: String = "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F",
        status: ConnectionStatus
    ) -> DAppConnection {
        DAppConnection(
            id: id, name: "Yappr", url: "yap.pr", status: status,
            updatedAt: Date(timeIntervalSince1970: 1_773_132_300))
    }

    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let nowMilliseconds: Int64 = 1_800_000_000_000
    private static let app = Data(repeating: 0xA1, count: 32)
    private static let sessionKeyHash = Data(repeating: 0x11, count: 20)
    private static func key(
        keyId: Int32,
        purpose: KeyPurpose = .authentication,
        securityLevel: SecurityLevel = .high,
        keyType: KeyType = .ecdsaHash160,
        data: Data,
        disabledAt: Int64? = nil,
        totalBudget: UInt64? = nil,
        expiresAt: Int64? = nil
    ) -> ManagedIdentity.IdentityPublicKeyInfo {
        ManagedIdentity.IdentityPublicKeyInfo(
            keyId: keyId, purpose: purpose, securityLevel: securityLevel, keyType: keyType,
            readOnly: false, disabledAt: disabledAt, data: data, totalBudget: totalBudget, expiresAt: expiresAt)
    }

    private static func data(hex: String) -> Data? {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex),
                  let byte = UInt8(hex[index ..< next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return Data(bytes)
    }
}

// MARK: - Identity snapshot from the proved keys read

extension PlatformDashConnectDataSourceTests {
    private static let snapshotIdentity = Data(repeating: 0x11, count: 32)

    private static func keyInfo(
        _ id: Int32, disabledAt: Int64? = nil, totalBudget: UInt64? = nil, expiresAt: Int64? = nil
    ) -> ManagedIdentity.IdentityPublicKeyInfo {
        ManagedIdentity.IdentityPublicKeyInfo(
            keyId: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160, readOnly: false,
            disabledAt: disabledAt, data: Data(repeating: UInt8(id), count: 20),
            totalBudget: totalBudget, expiresAt: expiresAt)
    }

    func testTheSnapshotCarriesTheProvedBlockTime() throws {
        let fetched = FetchedIdentityPublicKeys(
            keys: [FetchedIdentityPublicKey(key: Self.keyInfo(0), expiredAtProofTime: false)],
            blockTimeMs: 1_790_000_000_123)

        let (snapshot, _) = try PlatformDashConnectDataSource.identitySnapshot(
            identityId: Self.snapshotIdentity, revision: 3, fetched: fetched, bindings: [])

        XCTAssertEqual(snapshot.platformTime, 1_790_000_000_123)
        XCTAssertEqual(snapshot.revision, 3)
    }

    func testTheSnapshotKeepsADisabledKeyWithItsTime() throws {
        let fetched = FetchedIdentityPublicKeys(
            keys: [
                FetchedIdentityPublicKey(key: Self.keyInfo(0), expiredAtProofTime: false),
                FetchedIdentityPublicKey(key: Self.keyInfo(5, disabledAt: 1_780_000_000_000), expiredAtProofTime: false),
            ],
            blockTimeMs: 1_790_000_000_000)

        let (snapshot, keys) = try PlatformDashConnectDataSource.identitySnapshot(
            identityId: Self.snapshotIdentity, revision: 1, fetched: fetched, bindings: [])

        XCTAssertEqual(snapshot.keys.map(\.id), [0, 5])
        XCTAssertEqual(snapshot.keys.first { $0.id == 5 }?.disabledAt, 1_780_000_000_000)
        XCTAssertEqual(keys.map(\.keyId), [0, 5])
    }

    func testAReadThatFindsNoIdentityIsNoSnapshot() {
        let fetched = FetchedIdentityPublicKeys(keys: nil, blockTimeMs: 1_790_000_000_000)

        XCTAssertThrowsError(try PlatformDashConnectDataSource.identitySnapshot(
            identityId: Self.snapshotIdentity, revision: 1, fetched: fetched, bindings: [])
        ) { error in
            guard case DashConnectPlatformError.noIdentity = error else {
                return XCTFail("expected noIdentity, got \(error)")
            }
        }
    }
}

/// AC-11: a request answered before is refused before any PIN, whether this
/// wallet's record, a response on Platform or the request's own auth keys on
/// the identity tell it; a lookup that fails is never "not answered".
final class AppConnectAnsweredTests: XCTestCase {
    private static let identity = Data(repeating: 0x01, count: 32)
    private static let app = Data(repeating: 0xA1, count: 32)
    private static let otherApp = Data(repeating: 0xA2, count: 32)
    private static let requestHash = Data(repeating: 0xEE, count: 20)
    /// The hash160 of the auth key the request derives (`authKeyLeaf`).
    private static let requestKeyHash = Data(repeating: 0x77, count: 20)
    /// That key's point.
    private static let requestPublicKey = Data([0x02]) + Data(repeating: 0x66, count: 32)
    private static let requestKey = AppConnect.DerivedPublicKey(
        publicKey: requestPublicKey, publicKeyHash160: requestKeyHash)

    private struct LookupFailed: Error {}

    private static func key(
        id: UInt32 = 10, data: Data = requestKeyHash, purpose: KeyPurpose = .authentication,
        keyType: KeyType = .ecdsaHash160, expiresAt: UInt64? = nil, disabledAt: UInt64? = nil
    ) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: id, purpose: purpose, securityLevel: .high, keyType: keyType, data: data, readOnly: false,
            bound: .singleContract(app), boundKnown: true, totalBudget: 1000, expiresAt: expiresAt, disabledAt: disabledAt)
    }

    private static func snapshot(_ keys: [AppConnect.PlatformKey]) -> AppConnect.IdentitySnapshot {
        AppConnect.IdentitySnapshot(identityId: identity, revision: 5, keys: keys, platformTime: 1_800_000_000_000)
    }

    private static func intent(app: Data = app, requestHash: Data = requestHash) -> AppConnect.ConnectionIntent {
        AppConnect.ConnectionIntent(
            id: UUID(), identityId: identity, appId: app, appLabel: "App", appUrl: "", requestHash: requestHash,
            connectionId: nil, keys: [], sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: nil, responseRemoved: true, createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
    }

    private func state(
        lookup: Result<Bool, Error>, keys: [AppConnect.PlatformKey] = [], tie: [AppConnect.DerivedPublicKey] = [requestKey],
        intents: [AppConnect.ConnectionIntent] = []
    ) -> AppConnect.AnsweredState {
        AppConnect.answeredState(
            responseLookup: lookup, requestAuthKeys: tie, snapshot: Self.snapshot(keys), intents: intents,
            appId: Self.app, requestHash: Self.requestHash)
    }

    // MARK: Response on Platform

    func testAResponseOnPlatformMeansAnswered() {
        XCTAssertEqual(state(lookup: .success(true)), .answered)
    }

    // MARK: Keys on Platform

    func testTheRequestsAuthKeyOnTheIdentityMeansAnsweredEvenWithoutAResponse() {
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key()]), .answered)
    }

    /// The wallet registers the point; a build from before registered its
    /// hash160. A request answered by either is spent for both.
    func testTheRequestsAuthKeyMeansAnsweredInEitherFormItWasRegistered() {
        let point = Self.key(data: Self.requestPublicKey, keyType: .ecdsaSecp256k1)
        XCTAssertEqual(state(lookup: .success(false), keys: [point]), .answered, "the point")
        XCTAssertEqual(state(lookup: .failure(LookupFailed()), keys: [point]), .answered, "the point, lookup failed")
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key()]), .answered, "the hash160")
        XCTAssertEqual(
            state(lookup: .success(false), keys: [Self.key(data: Self.requestPublicKey, keyType: .ecdsaSecp256k1, disabledAt: 1)]),
            .answered, "the point, turned off")
    }

    func testAKeyHoldingTheOtherFormsBytesIsNotTheRequestsAuthKey() {
        XCTAssertEqual(
            state(lookup: .success(false), keys: [Self.key(data: Self.requestKeyHash, keyType: .ecdsaSecp256k1)]),
            .notAnswered, "the hash under the point's type")
        XCTAssertEqual(
            state(lookup: .success(false), keys: [Self.key(data: Self.requestPublicKey, keyType: .ecdsaHash160)]),
            .notAnswered, "the point under the hash's type")
        XCTAssertEqual(
            state(lookup: .success(false), keys: [Self.key(data: Self.requestPublicKey, keyType: .bls12_381)]),
            .notAnswered, "another key type")
    }

    func testADerivedKeysHashIsTheHash160OfItsPoint() throws {
        let derived = try AppConnect.DerivedPublicKey(publicKey: Self.requestPublicKey)
        XCTAssertEqual(derived.publicKey, Self.requestPublicKey)
        XCTAssertEqual(derived.publicKeyHash160, try KeyExchangeCrypto.hash160(Self.requestPublicKey))
        XCTAssertTrue(derived.isKey(ofType: .ecdsaSecp256k1, data: derived.publicKey))
        XCTAssertTrue(derived.isKey(ofType: .ecdsaHash160, data: derived.publicKeyHash160))
    }

    func testTheRequestsAuthKeyMeansAnsweredWhetherItIsOffOrExpired() {
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key(disabledAt: 1)]), .answered, "disabled")
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key(expiresAt: 1)]), .answered, "expired")
    }

    func testTheRequestsAuthKeyMeansAnsweredWhenTheResponseLookupFailed() {
        XCTAssertEqual(state(lookup: .failure(LookupFailed()), keys: [Self.key()]), .answered)
    }

    func testAKeyThatIsNotTheRequestsAuthKeyDoesNotMeanAnswered() {
        let other = Data(repeating: 0x55, count: 20)
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key(data: other)]), .notAnswered, "other payload")
        XCTAssertEqual(
            state(lookup: .success(false), keys: [Self.key(purpose: .encryption, keyType: .ecdsaSecp256k1)]),
            .notAnswered, "an encryption key")
    }

    func testARequestWithoutAuthKeysHasNoKeyTie() {
        XCTAssertEqual(state(lookup: .success(false), keys: [Self.key()], tie: []), .notAnswered)
    }

    // MARK: This wallet's record (built; regression guard)

    func testAnIntentOfThisWalletForTheRequestMeansAnswered() {
        XCTAssertEqual(state(lookup: .success(false), intents: [Self.intent()]), .answered)
    }

    func testAnIntentOfThisWalletMeansAnsweredWhenTheLookupFailed() {
        XCTAssertEqual(state(lookup: .failure(LookupFailed()), intents: [Self.intent()]), .answered)
    }

    func testAnIntentOfAnotherAppOrAnotherRequestDoesNotMeanAnswered() {
        let intents = [Self.intent(app: Self.otherApp), Self.intent(requestHash: Data(repeating: 0x11, count: 20))]
        XCTAssertEqual(state(lookup: .success(false), intents: intents), .notAnswered)
    }

    // MARK: Neither, and a lookup that fails

    func testNeitherAResponseNorKeysNorAnIntentMeansNotAnswered() {
        XCTAssertEqual(state(lookup: .success(false)), .notAnswered)
    }

    func testAFailedLookupWithNothingElseToGoOnIsUncheckableNeverNotAnswered() {
        let result = state(lookup: .failure(LookupFailed()))
        XCTAssertEqual(result, .uncheckable)
        XCTAssertNotEqual(result, .notAnswered)
    }

    // MARK: Reading the document list

    func testADocumentInTheListMeansAResponseExists() throws {
        let list: [String: Any] = ["documents": [["$id": "someId"]]]
        XCTAssertTrue(try AppConnect.responseExists(inDocumentList: list))
    }

    func testAnEmptyListMeansNoResponse() throws {
        let none: [[String: Any]] = []
        XCTAssertFalse(try AppConnect.responseExists(inDocumentList: ["documents": none]))
    }

    func testAListWithoutADocumentsArrayIsAFailureNotNoResponse() {
        XCTAssertThrowsError(try AppConnect.responseExists(inDocumentList: [:]))
        XCTAssertThrowsError(try AppConnect.responseExists(inDocumentList: ["documents": "nope"]))
    }
}

// MARK: - Connections page availability (AC-24, AC-26)

/// `ConnectionsViewModel.availability(protocolVersion:)` is the pure rule the
/// Connections page is gated by: the protocol version read at runtime, and
/// nothing else. The view model has no injected version read, so the rule is
/// tested as a function of the read's result.
extension ConnectionsViewModelPurchaseTests {
    private struct VersionReadFailed: Error {}

}

// MARK: - Legacy codes

/// A `dash-key:` / `dash-st:` code gets one answer, whatever the wallet is
/// doing, and it shows where the user is looking.
extension ConnectionsViewModelPurchaseTests {
    private static var refusal: String { AppConnect.legacyCodeRefusal.localizedDescription }

    func testEveryLegacyCodeIsRefusedOnThePageAndNeverParsed() {
        for uri in DashConnectUriTests.legacyUris {
            let spy = LoginApprovalSpy(shown: [])
            let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
            viewModel.onURIReceived(uri)
            XCTAssertEqual(viewModel.message?.text, Self.refusal, "link \(uri)")
            viewModel.message = nil
            viewModel.onQRScanned(" \(uri)\n")
            XCTAssertEqual(viewModel.message?.text, Self.refusal, "code \(uri)")
            XCTAssertEqual(spy.parseCount, 0)
        }
    }

    func testALegacyCodeIsRefusedBeforeTheUsernameIsAskedFor() {
        for state in [ConnectionsViewModel.UsernameState.missing, .unknown] {
            let viewModel = ConnectionsViewModel(
                dataSource: LoginApprovalSpy(shown: []), featureUnavailable: false, usernameState: { state })
            viewModel.onQRScanned("dash-st:abc?n=t&v=1")
            XCTAssertEqual(viewModel.message?.text, Self.refusal, "\(state)")
        }
    }

    func testALegacyCodeOverAnApprovalIsRefusedOnItsSheet() async {
        let shown = Self.consent(identityId: "identity-a")
        let viewModel = ConnectionsViewModel(dataSource: LoginApprovalSpy(shown: [shown]), featureUnavailable: false)
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approveError = "own note"
        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        // A newcomer's refusal: its own note, which leaves the approval's.
        XCTAssertEqual(viewModel.anotherRequestNote, Self.refusal)
        XCTAssertEqual(viewModel.approveError, "own note")
        XCTAssertEqual(viewModel.pendingRequest, shown)
        XCTAssertNil(viewModel.message)
    }

    func testALegacyCodeOverTheReturnStepIsRefusedOnItAndKeepsIt() async throws {
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest(Self.callbackUri)
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")], loginRequest: request)
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, openURL: { _ in })
        viewModel.onURIReceived("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.denyPendingRequest(asksToReturn: true)
        let asked = try XCTUnwrap(viewModel.pendingReturn)
        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        XCTAssertEqual(viewModel.returnStepNote, Self.refusal)
        XCTAssertEqual(viewModel.pendingReturn, asked)
        XCTAssertNil(viewModel.message)
    }

    /// A newer link still resolving neither replaces the return step nor
    /// says it did not read over it, once a legacy code was refused there.
    func testALegacyCodeOverTheReturnStepSupersedesALinkStillResolving() async throws {
        for failure in [nil, DashConnectPlatformError.noIdentity] as [DashConnectPlatformError?] {
            var request = MockDashConnectDataSource.sampleLoginRequest
            request.appConnect = try DashConnectUri.parseConnectRequest(Self.callbackUri)
            let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")], loginRequest: request)
            let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, openURL: { _ in })
            viewModel.onURIReceived("login")
            await waitUntil { viewModel.pendingRequest != nil }
            viewModel.denyPendingRequest(asksToReturn: true)
            let asked = try XCTUnwrap(viewModel.pendingReturn)

            spy.parseFailure = failure
            viewModel.onURIReceived("login")
            viewModel.onURIReceived("dash-key:abc?n=t&v=2")
            await waitUntil { spy.parseCount == 2 }
            try? await Task.sleep(nanoseconds: 50_000_000)

            XCTAssertEqual(viewModel.pendingReturn, asked)
            XCTAssertEqual(viewModel.returnStepNote, Self.refusal)
            XCTAssertNil(viewModel.pendingRequest)
            XCTAssertNil(viewModel.message)
        }
    }

    func testALegacyCodeOverAConnectionSheetIsRefusedOnItAlsoDuringADisconnect() async throws {
        let spy = ConnectionStatusSpy(rows: [Self.connection])
        spy.disconnectSucceeds = true
        spy.disconnectDelay = 300_000_000
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        await waitUntil { !viewModel.connections.isEmpty }
        let item = viewModel.rows(for: .active)[0]
        viewModel.showConnection(item)
        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        XCTAssertEqual(viewModel.connectionSheetMessage?.text, Self.refusal)
        viewModel.disconnect(try XCTUnwrap(item.connection))
        viewModel.onURIReceived("dash-st:abc?n=t&v=1")
        XCTAssertEqual(viewModel.connectionSheetMessage?.text, Self.refusal)
        XCTAssertNil(viewModel.message)
        await waitUntil { !viewModel.isDisconnecting }
    }

    /// The page's alert and a sheet cannot both show: a request still
    /// resolving publishes nothing once the refusal is up.
    func testALegacyCodeSupersedesARequestStillResolving() async {
        let spy = LoginApprovalSpy(shown: [Self.consent(identityId: "identity-a")])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        viewModel.onQRScanned("login")
        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        XCTAssertEqual(viewModel.message?.text, Self.refusal)
        await waitUntil { spy.parseCount == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(viewModel.pendingRequest)
        XCTAssertTrue(viewModel.mayScan())
    }
}

// MARK: - Connections page on mainnet (ADR-0053)

extension ConnectionsViewModelPurchaseTests {
    /// With no network selection stored the wallet is on mainnet, and the
    /// page built with its default availability is open there.
    func testThePageIsAvailableOnMainnetByDefault() {
        let key = "CURRENT_CHAIN_TYPE_KEY"
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        defer { defaults.set(stored, forKey: key) }
        XCTAssertTrue(WalletEnvironment.isMainnet)

        // No data source injected: the page builds its own, as in the app.
        let viewModel = ConnectionsViewModel()

        XCTAssertFalse(viewModel.featureUnavailable)
        XCTAssertTrue(
            ConnectionsViewModel.defaultDataSource(featureUnavailable: viewModel.featureUnavailable)
                is PlatformDashConnectDataSource)
    }
}

// MARK: - Removing a Refused row (AC-20b, T27 R8)

extension ConnectionsViewModelPurchaseTests {
    func testRemovingARefusedRowAsksNoPinAndWritesNothing() async {
        let spy = LoginApprovalSpy(shown: [])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)
        let refused = DAppConnection(
            id: "refused-1", name: "Yap", url: "yap.pr", status: .refused, updatedAt: Date(timeIntervalSince1970: 1_800_000_000))

        viewModel.removeConnection(refused)
        await waitUntil { !spy.removedIds.isEmpty }

        // `disconnect` is the call that asks for the PIN and writes to Platform.
        XCTAssertEqual(spy.removedIds, ["refused-1"])
        XCTAssertEqual(spy.disconnectCallCount, 0)
        XCTAssertNil(viewModel.message)
    }
}

// MARK: - Declining the approve sheet (AC-04)

/// Deny and a cancelled PIN write nothing and do not spend the request: the
/// data source's only writing entry point, `approveLogin`, is either never
/// called or throws, nothing is added to the connections, and the same request
/// opened again can be approved.
extension ConnectionsViewModelPurchaseTests {
    private static let callbackUri = "dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62"

    func testDenyingTheApproveSheetWritesNothingAndTheRequestCanBeApprovedWhenOpenedAgain() async {
        let shown = Self.consent(identityId: "identity-a")
        let spy = LoginApprovalSpy(shown: [shown])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.denyPendingRequest(asksToReturn: true)

        XCTAssertNil(viewModel.pendingRequest)
        XCTAssertNil(viewModel.approveError)
        XCTAssertEqual(spy.approvedConsents, [], "Deny asks for no approval, so nothing is added to the identity or to history")
        XCTAssertEqual(viewModel.connections, [])

        // Not spent: while it is fresh, the user opens it again and approves.
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertEqual(viewModel.pendingRequest, shown)
        viewModel.approvePendingRequest()
        await waitUntil { viewModel.pendingRequest == nil }

        XCTAssertEqual(spy.approvedConsents, [shown])
    }

    // MARK: - R2: a link received while the version read is out

    /// An app that asked through a link is told the user declined once the
    /// user agrees to return; one that asked through a scanned code is
    /// answered on the other screen.
    func testDenyingALinkRequestTellsTheAppTheUserDeclinedAndAScannedOneOpensNothing() async throws {
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest(Self.callbackUri)
        let shown = Self.consent(identityId: "identity-a")

        let linkSpy = LoginApprovalSpy(shown: [shown], loginRequest: request)
        let linkOpened = OpenedURLs()
        let linked = ConnectionsViewModel(dataSource: linkSpy, featureUnavailable: false, openURL: { linkOpened.urls.append($0) })
        linked.onURIReceived("login")
        await waitUntil { linked.pendingRequest != nil }
        linked.denyPendingRequest(asksToReturn: true)
        XCTAssertEqual(linkOpened.urls, [], "the return is asked about first")
        linked.openPendingReturn()

        XCTAssertEqual(linkOpened.urls.count, 1)
        XCTAssertEqual(linkOpened.urls.first?.host, "yap.pr")
        XCTAssertEqual(linkOpened.urls.first?.absoluteString.contains("ac=declined"), true)
        XCTAssertEqual(linkSpy.approvedConsents, [])

        let scanSpy = LoginApprovalSpy(shown: [shown], loginRequest: request)
        let scanOpened = OpenedURLs()
        let scanned = ConnectionsViewModel(dataSource: scanSpy, featureUnavailable: false, openURL: { scanOpened.urls.append($0) })
        scanned.onQRScanned("login")
        await waitUntil { scanned.pendingRequest != nil }
        scanned.denyPendingRequest(asksToReturn: true)

        XCTAssertEqual(scanOpened.urls, [])
        XCTAssertEqual(scanSpy.approvedConsents, [])
    }

    /// While the approval runs (the sheet's connecting state) Deny does
    /// nothing: the sheet is not dismissed and the approval is not cut off.
    func testDenyIsIgnoredWhileTheApprovalIsConnecting() async {
        let shown = Self.consent(identityId: "identity-a")
        let spy = LoginApprovalSpy(shown: [shown])
        spy.suspendsApproval = true
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false)

        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { spy.isApprovalSuspended }
        XCTAssertTrue(viewModel.isApproving)

        viewModel.denyPendingRequest(asksToReturn: true)
        XCTAssertEqual(viewModel.pendingRequest, shown, "dismissal is locked while connecting")

        spy.releaseApproval()
        await waitUntil { viewModel.pendingRequest == nil }
        XCTAssertEqual(spy.approvedConsents, [shown])
    }
}

// MARK: - A timed-out write, per write (T12, ADR 0009, AC-08 / AC-17 / AC-21)

/// What the data source does after a Platform write the executor ended with
/// `timedOut` (or `failed`), one test per write. The executor is the real one
/// with a clock that fires at once and a submit that never returns; the
/// decision is `AppConnect.nextStep(after:outcome:at:)`, the one function the
/// four writes of `PlatformDashConnectDataSource` switch on after
/// `AppConnectWriteExecutor.run`. A timeout says nothing of what Platform did
/// (spec AC-20, ADR 0004): only the next read decides, so no timeout is ever a
/// refusal and none is ever reported as published or deleted.
final class AppConnectWriteTimeoutTests: XCTestCase {
    private static let at = Date(timeIntervalSince1970: 1_773_132_300)

    /// An executor whose submit runs `submit`. Its timer fires at once when
    /// the write is meant to time out, and never otherwise, so a submit that
    /// returns or throws is not raced by the timer.
    private static func executor(
        timesOut: Bool,
        submit: @escaping @Sendable (PlatformWrite) async throws -> Void
    ) -> AppConnectWriteExecutor {
        AppConnectWriteExecutor(
            sleep: { _ in if !timesOut { try await Task.sleep(for: .seconds(1_000_000)) } },
            log: { _ in }, submit: submit)
    }

    /// A submit that never returns on its own.
    private static let hang: @Sendable (PlatformWrite) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(1_000_000))
    }

    /// With no `submit` the write hangs and times out; with one, it ends as
    /// `submit` does.
    private func nextStep(
        after write: PlatformWrite, submit: (@Sendable (PlatformWrite) async throws -> Void)? = nil
    ) async -> AppConnect.WriteNextStep {
        let outcome = await Self.executor(timesOut: submit == nil, submit: submit ?? Self.hang).run(write)
        return AppConnect.nextStep(after: write, outcome: outcome, at: Self.at)
    }

    // MARK: updateKeys (the approval's identity update)

    func testAnIdentityUpdateThatTimedOutIsReadAgainAndNeverRecordedAsARefusal() async {
        let step = await nextStep(after: .updateKeys(add: [10, 11], disable: [4]))
        XCTAssertEqual(step, .readIdentity, "a timed-out update is not a verdict: the intent stays Confirming until a read decides")
    }

    func testAnIdentityUpdateThatFailedWithoutAVerdictIsReadAgain() async {
        let step = await nextStep(after: .updateKeys(add: [10], disable: [])) { _ in
            throw SDKError.networkError("connection lost")
        }
        XCTAssertEqual(step, .readIdentity)
    }

    func testAConsensusRejectionOfTheIdentityUpdateStillRecordsTheRefusal() async {
        let rejection = SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
        let step = await nextStep(after: .updateKeys(add: [10], disable: [])) { _ in throw rejection }
        XCTAssertEqual(step, .recordRefusal(AppConnect.ConsensusRefusal(code: 10_212, at: Self.at)))
    }

    func testAnIdentityUpdateThatWasSubmittedNeedsNoRead() async {
        let step = await nextStep(after: .updateKeys(add: [10], disable: [])) { _ in }
        XCTAssertEqual(step, .done)
    }

    // MARK: publish

    func testAPublishThatTimedOutIsNotReportedPublishedUntilTheResponseIsSeen() async {
        let step = await nextStep(after: .publish(requestHash: Data([1, 2, 3])))
        XCTAssertEqual(step, .lookUpResponse, "only a read of Platform's documents says the response is published")
    }

    func testAPublishThatFailedIsCheckedAgainstPlatformToo() async {
        let step = await nextStep(after: .publish(requestHash: Data([1, 2, 3]))) { _ in
            throw SDKError.networkError("connection lost")
        }
        XCTAssertEqual(step, .lookUpResponse)
    }

    // MARK: fence

    func testAFenceThatTimedOutStopsTheDisconnect() async {
        let step = await nextStep(after: .fence(keyIds: [7]))
        XCTAssertEqual(step, .stop)
    }

    /// Through the real `submitDisconnect`, which sends what production sends
    /// (`.updateKeys(add:disable:)`): the update that timed out ends the run,
    /// the updates after it are not sent, and every key of the plan that was
    /// not turned off is reported still live. The next run, with the write
    /// going through, carries the whole plan.
    func testADisconnectWhoseUpdateTimedOutStopsAndReportsKeysStillLiveThenRunsForward() async {
        let disable = (0 ..< UInt32(AppConnect.maxKeysDisabledPerUpdate + 1)).map { 100 + $0 }
        let plan = AppConnect.DisconnectPlan(disable: disable, fence: [7])
        XCTAssertEqual(plan.updates.count, 2, "the plan needs two updates for the stop to leave one unsent")

        let sent = WriteLog()
        let hanging = Self.executor(timesOut: true) { write in
            sent.record(write)
            try await Self.hang(write)
        }
        let stopped = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: hanging, now: { Self.at })
        XCTAssertTrue(stopped.progress.stopped)
        XCTAssertEqual(sent.kinds, ["updateKeys"], "the update after the timed-out one is not sent, and none is a fence")
        XCTAssertEqual(stopped.progress.turnedOff, [])
        XCTAssertEqual(stopped.progress.stillLive.sorted(), disable, "every key of the plan is still live")
        XCTAssertNotNil(stopped.failure)

        let going = Self.executor(timesOut: false) { _ in }
        let next = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: going, now: { Self.at })
        XCTAssertFalse(next.progress.stopped)
        XCTAssertEqual(next.progress.turnedOff.sorted(), disable)
        XCTAssertEqual(next.progress.stillLive, [])
        XCTAssertNil(next.failure)
    }

    // MARK: The disconnect's write path (T20: R9, R11, R13, R17)

    /// An executor whose timer is real and short: a submit that returns is
    /// never raced by it, one that hangs is ended after 100 ms.
    private static func quickExecutor(
        submit: @escaping @Sendable (PlatformWrite) async throws -> Void
    ) -> AppConnectWriteExecutor {
        AppConnectWriteExecutor(
            timeout: .milliseconds(100), sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: submit)
    }

    private static func liveKey(_ id: UInt32, disabledAt: UInt64? = nil) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: UInt8(truncatingIfNeeded: id), count: 20), readOnly: false, bound: nil,
            boundKnown: false, totalBudget: nil, expiresAt: nil, disabledAt: disabledAt)
    }

    private static func read(_ keys: [AppConnect.PlatformKey]) -> AppConnect.IdentitySnapshot {
        AppConnect.IdentitySnapshot(
            identityId: Data(repeating: 0x01, count: 32), revision: 9, keys: keys, platformTime: 1_800_000_000_000)
    }

    /// R13: a Confirming connection's disconnect plans only fences. When its
    /// write times out the progress names the fence, so the result is not a
    /// clean all-zero one.
    func testAFenceOnlyDisconnectWhoseWriteTimedOutReportsTheFenceNotPlaced() async {
        let log = WriteLog()
        let plan = AppConnect.DisconnectPlan(disable: [], fence: [7])
        let executor = Self.quickExecutor { write in
            log.record(write)
            try await Task.sleep(for: .seconds(1_000_000))
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: executor, now: { Self.at })

        XCTAssertTrue(submission.progress.stopped)
        XCTAssertEqual(submission.progress.unplacedFences, [7], "the fence of the update that timed out is carried")
        XCTAssertNotNil(submission.failure)
        XCTAssertEqual(log.kinds, ["updateKeys"], "nothing else is sent after the stop")

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 1, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [], after: nil, submission: submission)
        XCTAssertEqual(result.fencesNotPlaced, 1, "the sign-in can still land: this is not a clean result")
        XCTAssertEqual(result.fencesLeftOn, 0, "no read shows the fence on the identity: it is not a placed fence")
        XCTAssertEqual(result.keysStillLive, 0, "a fence is not an app key")
        XCTAssertEqual(result.keysTurnedOff, 0)
    }

    /// R13 mixed case: 7 fences and 3 disables are two updates; the second is
    /// fence-only and fails. The fence keys of the first were added and, with
    /// phase 2 skipped, are left on as well.
    func testADisconnectWhoseFenceOnlySecondUpdateFailedReportsEveryFenceLeft() async {
        let log = WriteLog()
        let fences: [UInt32] = [20, 21, 22, 23, 24, 25, 26]
        let plan = AppConnect.DisconnectPlan(disable: [10, 11, 12], fence: fences)
        XCTAssertEqual(plan.updates.map(\.disable), [[10, 11, 12], []])
        let executor = Self.quickExecutor { write in
            if log.record(write) == 2 { throw SDKError.networkError("connection lost") }
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: executor, now: { Self.at })

        XCTAssertTrue(submission.progress.stopped)
        XCTAssertEqual(submission.progress.turnedOff, [10, 11, 12])
        XCTAssertEqual(submission.progress.unplacedFences, [26])
        XCTAssertEqual(submission.fencesLeftOn.sorted(), [20, 21, 22, 23, 24, 25], "added, and not turned off")
        XCTAssertEqual(log.kinds, ["updateKeys", "updateKeys"])
        XCTAssertEqual(
            submission.markKeyIds, Set([10, 11, 12, 20, 21, 22, 23, 24, 25, 26]),
            "T51 (L2): the done update's keys and fences, and the failed one's fence")

        // The read shows the first update's six fences on the identity, live.
        let after = Self.read([10, 11, 12].map { Self.liveKey($0, disabledAt: 1) } + [20, 21, 22, 23, 24, 25].map { Self.liveKey($0) })
        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 10, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [20, 21, 22, 23, 24, 25], after: after, submission: submission)
        XCTAssertEqual(result.fencesLeftOn, 6, "placed and still on")
        XCTAssertEqual(result.fencesNotPlaced, 1, "the failed update's fence is not on the read")
        XCTAssertEqual(result.keysStillLive, 0)
        XCTAssertEqual(result.keysTurnedOff, 3)
    }

    /// T51 (L2, AC-16, AC-19): the same split, the fence-only second update
    /// refused: the fences of the done update still mark, the refused one's
    /// does not.
    func testADisconnectWhoseFenceOnlySecondUpdateIsRefusedCountsTheDoneUpdatesFencesForTheMark() async {
        let log = WriteLog()
        let plan = AppConnect.DisconnectPlan(disable: [10, 11, 12], fence: [20, 21, 22, 23, 24, 25, 26])
        let executor = Self.quickExecutor { write in
            if log.record(write) == 2 {
                throw SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
            }
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(
            plan, executor: executor, now: { Self.at })

        XCTAssertTrue(submission.progress.stopped)
        XCTAssertEqual(submission.markKeyIds, Set([10, 11, 12, 20, 21, 22, 23, 24, 25]))
    }

    /// R17: phase 2 sends nothing when phase 1 stopped.
    func testTurningFencesOffIsSkippedWhenTheFirstPhaseStopped() async {
        let log = WriteLog()
        let plan = AppConnect.DisconnectPlan(disable: [], fence: [20, 21, 22, 23, 24, 25, 26])
        let executor = Self.quickExecutor { write in
            if log.record(write) == 2 { throw SDKError.networkError("connection lost") }
        }

        _ = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: executor, now: { Self.at })

        XCTAssertFalse(log.kinds.contains("fence"), "sent: \(log.kinds)")
    }

    /// R17: phase 2 stops at its first step that is not `.done`.
    func testTurningFencesOffStopsAtTheFirstBatchThatFailed() async {
        let log = WriteLog()
        let fences = (0 ..< UInt32(11)).map { 20 + $0 }
        let plan = AppConnect.DisconnectPlan(disable: [], fence: fences)
        XCTAssertEqual(plan.updates.count, 2)
        let executor = Self.quickExecutor { write in
            if case .fence = write { log.record(write); throw SDKError.networkError("connection lost") }
            log.record(write)
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(plan, executor: executor, now: { Self.at })

        XCTAssertEqual(log.kinds, ["updateKeys", "updateKeys", "fence"], "the second fence batch is not sent")
        XCTAssertFalse(submission.progress.stopped)
        XCTAssertEqual(submission.fencesLeftOn.sorted(), fences, "the failed batch and the unsent one stay on")
        XCTAssertNotNil(submission.failure)
    }

    /// T46 (K1, AC-16, AC-19): a run stopped by an update of unknown outcome
    /// may have landed the keys of every update it sent: those of the updates
    /// reported done, and those of the one that failed.
    func testAStoppedRunWhoseLastUpdateHasAnUnknownOutcomeCountsTheKeysOfEveryUpdateItSent() async {
        let disable = Array(1 ... UInt32(AppConnect.maxKeysDisabledPerUpdate + 1))
        let plan = AppConnect.DisconnectPlan(disable: disable, fence: [])
        XCTAssertEqual(plan.updates.count, 2)
        let log = WriteLog()
        let executor = Self.quickExecutor { write in
            if log.record(write) == 2 { throw SDKError.networkError("connection lost") }
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(
            plan, executor: executor, now: { Self.at })

        XCTAssertTrue(submission.progress.stopped)
        XCTAssertEqual(submission.markKeyIds, Set(disable), "the done update's keys and the failed one's")
    }

    /// T46 (K1, AC-16, AC-19): a refused update did not land, but the updates
    /// reported done before it did.
    func testAStoppedRunWhoseLastUpdateIsRefusedCountsOnlyTheKeysOfTheUpdatesReportedDone() async {
        let disable = Array(1 ... UInt32(AppConnect.maxKeysDisabledPerUpdate + 1))
        let plan = AppConnect.DisconnectPlan(disable: disable, fence: [])
        let log = WriteLog()
        let executor = Self.quickExecutor { write in
            if log.record(write) == 2 {
                throw SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
            }
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(
            plan, executor: executor, now: { Self.at })

        XCTAssertTrue(submission.progress.stopped)
        XCTAssertEqual(submission.markKeyIds, Set(plan.updates[0].disable), "only the done update's keys")
    }

    /// T46 (K1): a run that was not stopped and left no fence on leaves the
    /// mark to the read after.
    func testARunThatWasNotStoppedAndLeftNoFenceOnCountsNoKeyForTheMark() async {
        let plan = AppConnect.DisconnectPlan(disable: [1, 2], fence: [])
        let executor = Self.quickExecutor { _ in }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(
            plan, executor: executor, now: { Self.at })

        XCTAssertFalse(submission.progress.stopped)
        XCTAssertEqual(submission.markKeyIds, [])
    }

    /// T50 (L1, AC-18, AC-19): phase 1 finished and the update that turns
    /// the fences off failed: the fences left on hold the ids of the intents
    /// the disconnect ran on, so they count for the mark.
    func testARunWhoseFenceTurnOffFailedCountsTheFencesLeftOnForTheMark() async {
        let plan = AppConnect.DisconnectPlan(disable: [1], fence: [20, 21])
        let executor = Self.quickExecutor { write in
            if case .fence = write { throw SDKError.networkError("connection lost") }
        }

        let submission = await PlatformDashConnectDataSource.submitDisconnect(
            plan, executor: executor, now: { Self.at })

        XCTAssertFalse(submission.progress.stopped)
        XCTAssertEqual(submission.fencesLeftOn.sorted(), [20, 21])
        XCTAssertEqual(submission.markKeyIds, [20, 21])
    }

    /// R11/R16: still-live app keys come from the fresh read, not from the
    /// plan.
    func testStillLiveKeysAreCountedFromTheFreshReadOfAStoppedDisconnect() {
        let plan = AppConnect.DisconnectPlan(disable: [10, 11], fence: [])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.stillLive = [10, 11]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())
        // The update landed after all: key 10 shows disabled.
        let after = Self.read([Self.liveKey(10, disabledAt: 1), Self.liveKey(11)])

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 2, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [], after: after, submission: submission)

        XCTAssertEqual(result.keysStillLive, 1)
        XCTAssertEqual(result.keysTurnedOff, 1)
    }

    /// Of the keys turned off, those no intent names are counted on their
    /// own; one the read still shows live is not.
    func testUnrecordedKeysTurnedOffAreCountedFromTheFreshRead() {
        var plan = AppConnect.DisconnectPlan(disable: [30, 10, 20], fence: [])
        plan.unrecorded = [20, 30]
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.stillLive = [10, 20, 30]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())
        let after = Self.read([Self.liveKey(10, disabledAt: 1), Self.liveKey(20), Self.liveKey(30, disabledAt: 1)])

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 3, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [], after: after, submission: submission)

        XCTAssertEqual(result.keysTurnedOff, 2)
        XCTAssertEqual(result.unrecordedKeysTurnedOff, 1, "key 30 is off; key 20 still shows live")
    }

    /// R11/R16: only when the fresh read failed does `progress.stillLive` stand.
    func testStillLiveKeysComeFromTheProgressOnlyWhenTheFreshReadFailed() {
        let plan = AppConnect.DisconnectPlan(disable: [10, 11], fence: [])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.stillLive = [10, 11]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 2, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [], after: nil, submission: submission)

        XCTAssertEqual(result.keysStillLive, 2)
    }

    /// R11/R16: a leftover fence key of the wallet is in `plan.disable` but is
    /// not an app key; it is reported as a fence left on.
    func testALeftoverFenceKeyIsNotCountedAsAnAppKey() {
        let plan = AppConnect.DisconnectPlan(disable: [10, 50], fence: [])
        var progress = AppConnect.DisconnectProgress()
        progress.turnedOff = [10]
        progress.stopped = true
        progress.stillLive = [50]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())
        let after = Self.read([Self.liveKey(10, disabledAt: 1), Self.liveKey(50)])

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 1, leftoverFenceIds: [50], keysNotChecked: 0, fenceKeyIds: [50], after: after, submission: submission)

        XCTAssertEqual(result.keysStillLive, 0)
        XCTAssertEqual(result.fencesLeftOn, 1)
        XCTAssertEqual(result.keysTurnedOff, 1)
    }

    /// T32 (F3): a fence the after-read shows live was placed and not turned
    /// off: `fencesLeftOn` (no error). One the read does not show, or no read
    /// at all, was never placed: `fencesNotPlaced` (an error).
    func testAFenceTheAfterReadShowsOnIsPlacedAndOneItDoesNotShowIsNotPlaced() {
        let plan = AppConnect.DisconnectPlan(disable: [10], fence: [20, 21])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.turnedOff = [10]
        progress.unplacedFences = [21]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [20], failure: AppConnectWriteTimedOut())
        let after = Self.read([Self.liveKey(10, disabledAt: 1), Self.liveKey(20)])

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 3, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [20], after: after, submission: submission)

        XCTAssertEqual(result.fencesLeftOn, 1, "fence 20 is live on the read: placed, not turned off")
        XCTAssertEqual(result.fencesNotPlaced, 1, "fence 21 is not on the read: never placed")
    }

    /// T32 (F3): a fence whose update timed out but that the read shows live
    /// was placed after all.
    func testAnUnplacedFenceThatTheAfterReadShowsLiveIsReportedAsPlaced() {
        let plan = AppConnect.DisconnectPlan(disable: [], fence: [7])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.unplacedFences = [7]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 1, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [7],
            after: Self.read([Self.liveKey(7)]), submission: submission)

        XCTAssertEqual(result.fencesLeftOn, 1)
        XCTAssertEqual(result.fencesNotPlaced, 0)
    }

    /// T37 (G3): the intent's own key under a fence id is no fence: its
    /// sign-in landed before the fence could be placed, so it is an app key
    /// still live, and the user is told.
    func testTheIntentsOwnKeyUnderAFenceIdIsAnAppKeyStillLiveNotAPlacedFence() {
        let plan = AppConnect.DisconnectPlan(disable: [], fence: [7])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.unplacedFences = [7]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 1, leftoverFenceIds: [], keysNotChecked: 0, fenceKeyIds: [],
            after: Self.read([Self.liveKey(7)]), submission: submission)

        XCTAssertEqual(result.keysStillLive, 1, "the sign-in landed: its key is live")
        XCTAssertEqual(result.fencesLeftOn, 0)
        XCTAssertEqual(result.fencesNotPlaced, 0)
    }

    /// T37 (G4), T42 (H5): with no read after a run that was not stopped and
    /// whose update turning the fences off failed, a leftover fence the run
    /// turned off counts as nothing and a fence added and not turned off as
    /// placed and left on; no fence counts as not placed.
    func testWithNoReadAfterARunFencesAreSortedFromTheSubmission() {
        let plan = AppConnect.DisconnectPlan(disable: [10, 50], fence: [20])
        var progress = AppConnect.DisconnectProgress()
        progress.turnedOff = [10, 50]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [20], failure: AppConnectWriteTimedOut())

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 2, leftoverFenceIds: [50], keysNotChecked: 0, fenceKeyIds: [],
            after: nil, submission: submission)

        XCTAssertEqual(result.fencesLeftOn, 1, "fence 20 was added and not turned off")
        XCTAssertEqual(result.fencesNotPlaced, 0, "every fence was placed")
        XCTAssertEqual(result.keysStillLive, 0)
    }

    /// T37 (G4): with no read after a stopped run, a leftover fence the
    /// progress still has live is a placed fence left on, not an unplaced one.
    func testWithNoReadAfterAStoppedRunALeftoverFenceStillLiveIsPlaced() {
        let plan = AppConnect.DisconnectPlan(disable: [10, 50], fence: [])
        var progress = AppConnect.DisconnectProgress()
        progress.stopped = true
        progress.stillLive = [10, 50]
        let submission = PlatformDashConnectDataSource.DisconnectSubmission(
            progress: progress, fencesLeftOn: [], failure: AppConnectWriteTimedOut())

        let result = PlatformDashConnectDataSource.disconnectResult(
            plan: plan, appKeysOff: 1, leftoverFenceIds: [50], keysNotChecked: 0, fenceKeyIds: [],
            after: nil, submission: submission)

        XCTAssertEqual(result.fencesLeftOn, 1)
        XCTAssertEqual(result.fencesNotPlaced, 0)
        XCTAssertEqual(result.keysStillLive, 1, "key 10 went out in the update that failed")
    }

    // MARK: deleteResponse

    func testAResponseDeleteThatTimedOutIsNotMarkedRemovedUntilTheResponseIsGone() async {
        let step = await nextStep(after: .deleteResponse(documentId: Data([0x0A, 0x0B])))
        XCTAssertEqual(step, .lookUpResponse, "the response stays marked, and the next disconnect deletes it again unless a lookup finds it gone")
    }

    func testAResponseDeleteThatWasSubmittedIsDone() async {
        let step = await nextStep(after: .deleteResponse(documentId: Data([0x0A, 0x0B]))) { _ in }
        XCTAssertEqual(step, .done)
    }
}

/// The writes an executor submitted, in order.
private final class WriteLog: @unchecked Sendable {
    private let lock = NSLock()
    private var written: [PlatformWrite] = []

    /// Records `write`; returns how many writes there are now.
    @discardableResult
    func record(_ write: PlatformWrite) -> Int {
        lock.withLock { written.append(write); return written.count }
    }

    var kinds: [String] { lock.withLock { written.map(\.kind) } }
}

// MARK: - The data source's write paths (T21: R9; AC-08, AC-11, AC-20, AC-20b, AC-21)

/// What the data source does around each Platform write, through the real
/// code path with the real `AppConnectWriteExecutor` (a short real timer and
/// a submit that hangs, throws or returns) and plain values in place of the
/// live SDK. Each `PlatformDashConnectDataSource` static used here is the part
/// of a private method that follows its SDK-bound step; the private method
/// calls it with its context's stores, reads and signer.
final class AppConnectDataSourceWriteTests: XCTestCase {
    private static let at = Date(timeIntervalSince1970: 1_773_132_300)
    private static let identity = Data(repeating: 0x01, count: 32)
    private static let app = Data(repeating: 0xA1, count: 32)
    private static let installA = Data(repeating: 0xC1, count: 32)
    private static let installB = Data(repeating: 0xC2, count: 32)
    private static let requestHash = Data(repeating: 0xEE, count: 20)
    private static let documentId = Data(repeating: 0xDD, count: 32)

    private struct ReadFailed: Error {}

    /// A timer of 100 ms: a submit that returns is never raced by it, one that
    /// hangs is ended by it.
    private static func executor(
        submit: @escaping @Sendable (PlatformWrite) async throws -> Void
    ) -> AppConnectWriteExecutor {
        AppConnectWriteExecutor(
            timeout: .milliseconds(100), sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: submit)
    }

    private static let hang: @Sendable (PlatformWrite) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(1_000_000))
    }

    private static func authKey(_ id: UInt32) -> AppConnect.IntendedKey {
        AppConnect.IntendedKey(
            id: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: UInt8(truncatingIfNeeded: id), count: 20), readOnly: false,
            bound: .singleContract(app), totalBudget: 1000, expiresAt: nil)
    }

    private static func onPlatform(_ key: AppConnect.IntendedKey, disabledAt: UInt64? = nil) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: key.keyType, data: key.data,
            readOnly: key.readOnly, bound: key.bound, boundKnown: true, totalBudget: key.totalBudget,
            expiresAt: key.expiresAt, disabledAt: disabledAt)
    }

    private static func snapshot(_ keys: [AppConnect.PlatformKey] = []) -> AppConnect.IdentitySnapshot {
        AppConnect.IdentitySnapshot(identityId: identity, revision: 5, keys: keys, platformTime: 1_800_000_000_000)
    }

    private static func intent(
        keys: [UInt32], disables: [UInt32] = [], connectionId: Data? = installA, app: Data = app,
        responseDocumentId: Data? = nil, responseRemoved: Bool = false, refusal: AppConnect.ConsensusRefusal? = nil
    ) -> AppConnect.ConnectionIntent {
        var intent = AppConnect.ConnectionIntent(
            id: UUID(), identityId: identity, appId: app, appLabel: "App", appUrl: "", requestHash: requestHash,
            connectionId: connectionId, keys: keys.map(authKey), sentEncryptionKeyIds: [], disables: disables,
            response: AppConnect.ResponseValues(appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: responseDocumentId, responseRemoved: responseRemoved,
            createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
        intent.refusal = refusal
        return intent
    }

    /// Writes handed to the submit, whole.
    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var writes: [PlatformWrite] = []
        func record(_ write: PlatformWrite) { lock.withLock { writes.append(write) } }
        var all: [PlatformWrite] { lock.withLock { writes } }
    }

    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func hit() { lock.withLock { n += 1 } }
        var count: Int { lock.withLock { n } }
    }

    private final class MemoryIntentStore: AppConnectIntentStore, @unchecked Sendable {
        private var intents: [AppConnect.ConnectionIntent]
        let canPersist: Bool
        init(_ intents: [AppConnect.ConnectionIntent] = [], canPersist: Bool = true) {
            self.intents = intents
            self.canPersist = canPersist
        }
        func load() -> [AppConnect.ConnectionIntent] { intents }
        func save(_ intents: [AppConnect.ConnectionIntent]) { if canPersist { self.intents = intents } }
        func pinned(toWalletIdHex walletIdHex: String) -> any AppConnectIntentStore { self }
    }

    // MARK: 1. The identity update times out (AC-20)

    func testAnIdentityUpdateThatTimedOutLeavesTheIntentRecordedBeforeItConfirmingAndTheRequestSpent() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore()
        let recordedAtSubmit = Calls()
        let sent = Sent()
        let afterRecording = Calls()
        let executor = Self.executor { write in
            if store.load().contains(where: { $0.id == intent.id }) { recordedAtSubmit.hit() }
            sent.record(write)
            try await Self.hang(write)
        }

        var thrown: Error?
        do {
            _ = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
                intent, snapshot: Self.snapshot(), intents: store,
                makeExecutor: { executor }, now: { Self.at },
                afterRecording: { afterRecording.hit() },
                // No read shows the update: the cause stands.
                readAfterFailure: { throw $0 })
        } catch {
            thrown = error
        }

        XCTAssertTrue(thrown is AppConnectWriteTimedOut, "a timeout is not a verdict: \(String(describing: thrown))")
        XCTAssertEqual(recordedAtSubmit.count, 1, "the intent is in the store when the update is sent")
        XCTAssertEqual(afterRecording.count, 1)
        XCTAssertEqual(sent.all.count, 1)
        let stored = try XCTUnwrap(store.load().first { $0.id == intent.id })
        XCTAssertNil(stored.closedAt)
        XCTAssertNil(stored.refusal, "a timeout is never recorded as a refusal")
        XCTAssertEqual(AppConnect.status(of: stored, in: Self.snapshot()), .confirming)
        let failure = PlatformDashConnectDataSource.approvalFailure(after: try XCTUnwrap(thrown))
        XCTAssertEqual((failure as? AppConnect.Refusal)?.status, .failed, "the request is spent: the app is told it failed")
    }

    func testAnIdentityUpdateThatTimedOutButLandedReturnsTheReadThatShowsIt() async throws {
        let intent = Self.intent(keys: [13])
        let landed = Self.snapshot([Self.onPlatform(Self.authKey(13))])

        let result = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
            intent, snapshot: Self.snapshot(), intents: MemoryIntentStore(),
            makeExecutor: { Self.executor(submit: Self.hang) }, now: { Self.at },
            afterRecording: {}, readAfterFailure: { _ in landed })

        XCTAssertEqual(result, landed)
    }

    func testAnIdentityUpdateThatWasSubmittedNeedsNoRead() async throws {
        let reads = Calls()
        let result = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
            Self.intent(keys: [13]), snapshot: Self.snapshot(), intents: MemoryIntentStore(),
            makeExecutor: { Self.executor { _ in } }, now: { Self.at },
            afterRecording: {}, readAfterFailure: { reads.hit(); throw $0 })

        XCTAssertNil(result)
        XCTAssertEqual(reads.count, 0)
    }

    func testNothingIsSentWhenTheIntentCannotBeRecorded() async {
        let sent = Sent()
        do {
            _ = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
                Self.intent(keys: [13]), snapshot: Self.snapshot(), intents: MemoryIntentStore(canPersist: false),
                makeExecutor: { Self.executor { sent.record($0) } }, now: { Self.at },
                afterRecording: {}, readAfterFailure: { throw $0 })
            XCTFail("expected grantNotRecorded")
        } catch {
            XCTAssertEqual(error as? DashConnectPlatformError, .grantNotRecorded)
        }
        XCTAssertEqual(sent.all.count, 0, "keys no intent names are never submitted")
    }

    // MARK: 4. A consensus refusal of the identity update (AC-20b)

    func testAConsensusRefusalOfTheIdentityUpdateIsRecordedOnTheIntentAndShowsRefused() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore()
        let rejection = SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
        let reads = Calls()

        var thrown: Error?
        do {
            _ = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
                intent, snapshot: Self.snapshot(), intents: store,
                makeExecutor: { Self.executor { _ in throw rejection } }, now: { Self.at },
                afterRecording: {}, readAfterFailure: { reads.hit(); throw $0 })
        } catch {
            thrown = error
        }

        XCTAssertEqual(thrown as? DashConnectPlatformError, .networkRefused(code: 10_212))
        XCTAssertEqual(reads.count, 0, "a verdict needs no read")
        let stored = try XCTUnwrap(store.load().first { $0.id == intent.id })
        XCTAssertEqual(stored.refusal, AppConnect.ConsensusRefusal(code: 10_212, at: Self.at))
        XCTAssertEqual(AppConnect.status(of: stored, in: Self.snapshot()), .refused)
        let failure = PlatformDashConnectDataSource.approvalFailure(after: try XCTUnwrap(thrown))
        XCTAssertEqual(failure as? DashConnectPlatformError, .networkRefused(code: 10_212), "typed, so the app is told for good")
    }

    func testAFailureWithoutAVerdictIsNotRecordedAsARefusal() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore()

        _ = try? await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
            intent, snapshot: Self.snapshot(), intents: store,
            makeExecutor: { Self.executor { _ in throw SDKError.networkError("connection lost") } }, now: { Self.at },
            afterRecording: {}, readAfterFailure: { throw $0 })

        XCTAssertNil(try XCTUnwrap(store.load().first).refusal)
    }

    // MARK: 4b. An answered request is refused before any PIN (AC-11)

    func testARequestAnsweredBeforeIsRefusedWithoutAskingForAPIN() async {
        let pins = Calls()
        do {
            try await PlatformDashConnectDataSource.authorizeUnlessAnswered(
                answered: { .answered }, authorize: { pins.hit() })
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? AppConnect.Refusal)?.status, .failed, "spent: the app asks anew")
        }
        XCTAssertEqual(pins.count, 0)
    }

    func testARequestThatCannotBeCheckedIsRefusedWithoutAskingForAPIN() async {
        let pins = Calls()
        do {
            try await PlatformDashConnectDataSource.authorizeUnlessAnswered(
                answered: { .uncheckable }, authorize: { pins.hit() })
            XCTFail("expected answeredUncheckable")
        } catch {
            XCTAssertEqual(error as? DashConnectPlatformError, .answeredUncheckable)
        }
        XCTAssertEqual(pins.count, 0)
    }

    func testARequestNotAnsweredBeforeAsksForThePINOnce() async throws {
        let pins = Calls()
        try await PlatformDashConnectDataSource.authorizeUnlessAnswered(
            answered: { .notAnswered }, authorize: { pins.hit() })
        XCTAssertEqual(pins.count, 1)
    }

    // MARK: 2. The publish times out (AC-08, AC-20)

    func testAPublishThatTimedOutIsNotDeliveredUntilALookupFindsTheResponse() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore([intent])

        do {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent, intents: store, executor: Self.executor(submit: Self.hang), now: { Self.at },
                createdDocumentId: { nil }, lookUp: { nil })
            XCTFail("a publish nobody can find is not delivered")
        } catch {
            XCTAssertTrue(error is AppConnectWriteTimedOut, "\(error)")
        }
        XCTAssertNil(try XCTUnwrap(store.load().first).responseDocumentId, "never reported as published")
    }

    func testAPublishThatTimedOutIsDeliveredOnceALookupFindsTheResponse() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore([intent])

        try await PlatformDashConnectDataSource.publishAndRecord(
            intent, intents: store, executor: Self.executor(submit: Self.hang), now: { Self.at },
            createdDocumentId: { nil }, lookUp: { Self.documentId })

        let stored = try XCTUnwrap(store.load().first)
        XCTAssertEqual(stored.responseDocumentId, Self.documentId)
        XCTAssertFalse(stored.responseRemoved)
    }

    func testAPublishThatTimedOutWithAFailedLookupIsNotDelivered() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore([intent])

        do {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent, intents: store, executor: Self.executor(submit: Self.hang), now: { Self.at },
                createdDocumentId: { nil }, lookUp: { throw ReadFailed() })
            XCTFail("a lookup that fails says nothing")
        } catch {}
        XCTAssertNil(try XCTUnwrap(store.load().first).responseDocumentId)
    }

    func testAPublishThatWasSubmittedRecordsTheCreatedDocumentWithoutALookup() async throws {
        let intent = Self.intent(keys: [13])
        let store = MemoryIntentStore([intent])
        let lookups = Calls()

        try await PlatformDashConnectDataSource.publishAndRecord(
            intent, intents: store, executor: Self.executor { _ in }, now: { Self.at },
            createdDocumentId: { Self.documentId }, lookUp: { lookups.hit(); return nil })

        XCTAssertEqual(try XCTUnwrap(store.load().first).responseDocumentId, Self.documentId)
        XCTAssertEqual(lookups.count, 0)
    }

    // MARK: 3. The response delete times out

    func testAResponseDeleteThatTimedOutLeavesTheResponseMarkedWhileItIsStillThere() async throws {
        let intent = Self.intent(keys: [13], responseDocumentId: Self.documentId)
        let store = MemoryIntentStore([intent])

        await PlatformDashConnectDataSource.deleteResponse(
            documentId: Self.documentId, of: intent.id, intents: store,
            executor: Self.executor(submit: Self.hang), now: { Self.at }, lookUp: { Self.documentId })

        XCTAssertFalse(try XCTUnwrap(store.load().first).responseRemoved, "not reported deleted")
    }

    func testAResponseDeleteThatTimedOutAndWhoseLookupFailedLeavesTheResponseMarked() async throws {
        let intent = Self.intent(keys: [13], responseDocumentId: Self.documentId)
        let store = MemoryIntentStore([intent])

        await PlatformDashConnectDataSource.deleteResponse(
            documentId: Self.documentId, of: intent.id, intents: store,
            executor: Self.executor(submit: Self.hang), now: { Self.at }, lookUp: { throw ReadFailed() })

        XCTAssertFalse(try XCTUnwrap(store.load().first).responseRemoved)
    }

    func testAResponseDeleteThatTimedOutIsRemovedWhenALookupShowsItGone() async throws {
        let intent = Self.intent(keys: [13], responseDocumentId: Self.documentId)
        let store = MemoryIntentStore([intent])

        await PlatformDashConnectDataSource.deleteResponse(
            documentId: Self.documentId, of: intent.id, intents: store,
            executor: Self.executor(submit: Self.hang), now: { Self.at }, lookUp: { nil })

        XCTAssertTrue(try XCTUnwrap(store.load().first).responseRemoved, "it landed without confirming")
    }

    func testAResponseDeleteThatWasSubmittedIsRemovedWithoutALookup() async throws {
        let intent = Self.intent(keys: [13], responseDocumentId: Self.documentId)
        let store = MemoryIntentStore([intent])
        let lookups = Calls()

        await PlatformDashConnectDataSource.deleteResponse(
            documentId: Self.documentId, of: intent.id, intents: store,
            executor: Self.executor { _ in }, now: { Self.at }, lookUp: { lookups.hit(); return Self.documentId })

        XCTAssertTrue(try XCTUnwrap(store.load().first).responseRemoved)
        XCTAssertEqual(lookups.count, 0)
    }

    // MARK: 5. Remove of a Refused row (AC-20b)

    func testRemoveHidesARefusedConnectionAndTouchesNothingElse() throws {
        let refused = Self.intent(keys: [13], refusal: AppConnect.ConsensusRefusal(code: 10_212, at: Self.at))
        let otherApp = Self.intent(keys: [20], app: Data(repeating: 0xA2, count: 32))
        let store = MemoryIntentStore([refused, otherApp])

        let removed = PlatformDashConnectDataSource.hideRefused(
            appId: Self.app, intents: store, snapshot: Self.snapshot(), at: Self.at)

        XCTAssertTrue(removed)
        let loaded = store.load()
        XCTAssertEqual(try XCTUnwrap(loaded.first { $0.id == refused.id }).removedAt, Self.at)
        XCTAssertNil(try XCTUnwrap(loaded.first { $0.id == otherApp.id }).removedAt)
    }

    func testRemoveIgnoresAConnectionThatDoesNotShowRefused() throws {
        // Confirming (no refusal, its key not on the identity yet), and a refusal whose key landed after all.
        let confirming = Self.intent(keys: [13])
        let landed = Self.intent(keys: [14], refusal: AppConnect.ConsensusRefusal(code: 10_212, at: Self.at))
        for (name, intents, snapshot) in [
            ("confirming", [confirming], Self.snapshot()),
            ("landed", [landed], Self.snapshot([Self.onPlatform(Self.authKey(14))])),
        ] {
            let store = MemoryIntentStore(intents)
            XCTAssertFalse(
                PlatformDashConnectDataSource.hideRefused(appId: Self.app, intents: store, snapshot: snapshot, at: Self.at), name)
            XCTAssertEqual(store.load(), intents, "\(name): nothing is written")
        }
    }

    // MARK: 6. Supersede (AC-21)

    func testTheEarlierConnectionOfTheSameInstallIsTurnedOffInTheUpdateThatAddsTheNewKeys() async throws {
        let earlier = Self.intent(keys: [10, 11], connectionId: Self.installA)
        let sameAppOtherInstall = Self.intent(keys: [12], connectionId: Self.installB)
        let onIdentity = Self.snapshot([10, 11, 12].map { Self.onPlatform(Self.authKey($0)) })

        let superseded = PlatformDashConnectDataSource.supersededKeys(
            connectionId: Self.installA, appId: Self.app, snapshot: onIdentity,
            intents: [earlier, sameAppOtherInstall])
        XCTAssertEqual(superseded.disable, [10, 11], "the other install's key 12 stays")

        let new = Self.intent(keys: [13, 14], disables: superseded.disable, connectionId: Self.installA)
        let write = PlatformDashConnectDataSource.identityUpdateWrite(for: new, in: onIdentity)
        guard case .updateKeys(let add, let disable) = write else { return XCTFail("expected updateKeys, got \(write.kind)") }
        XCTAssertEqual(add, [13, 14])
        XCTAssertEqual(disable, [10, 11], "one update adds the new keys and turns the earlier ones off")

        // And it is that one update that is sent.
        let sent = Sent()
        _ = try await PlatformDashConnectDataSource.recordAndSubmitIdentityUpdate(
            new, snapshot: onIdentity, intents: MemoryIntentStore(),
            makeExecutor: { Self.executor { sent.record($0) } }, now: { Self.at },
            afterRecording: {}, readAfterFailure: { throw $0 })
        XCTAssertEqual(sent.all.map(\.kind), ["updateKeys"], "no separate update turns the earlier keys off")
        guard case .updateKeys(let sentAdd, let sentDisable)? = sent.all.first else { return XCTFail("nothing sent") }
        XCTAssertEqual(sentAdd, [13, 14])
        XCTAssertEqual(sentDisable, [10, 11])
    }

    func testADifferentInstallOfTheSameAppIsNotSuperseded() {
        let installA = Self.intent(keys: [10], connectionId: Self.installA)
        let onIdentity = Self.snapshot([Self.onPlatform(Self.authKey(10))])

        let superseded = PlatformDashConnectDataSource.supersededKeys(
            connectionId: Self.installB, appId: Self.app, snapshot: onIdentity, intents: [installA])

        XCTAssertEqual(superseded, AppConnect.DisconnectPlan(), "nothing to turn off, nothing to fence")
        let new = Self.intent(keys: [13], disables: superseded.disable, connectionId: Self.installB)
        guard case .updateKeys(_, let disable) = PlatformDashConnectDataSource.identityUpdateWrite(for: new, in: onIdentity) else {
            return XCTFail("expected updateKeys")
        }
        XCTAssertEqual(disable, [])
    }

    func testARequestWithoutAnInstallSupersedesNothing() {
        let installA = Self.intent(keys: [10], connectionId: Self.installA)
        let onIdentity = Self.snapshot([Self.onPlatform(Self.authKey(10))])

        let superseded = PlatformDashConnectDataSource.supersededKeys(
            connectionId: nil, appId: Self.app, snapshot: onIdentity, intents: [installA])

        XCTAssertEqual(superseded, AppConnect.DisconnectPlan())
    }

    func testAPendingEarlierConnectionOfTheSameInstallIsFencedFirst() {
        let pending = Self.intent(keys: [10], connectionId: Self.installA)

        let superseded = PlatformDashConnectDataSource.supersededKeys(
            connectionId: Self.installA, appId: Self.app, snapshot: Self.snapshot(), intents: [pending])

        XCTAssertEqual(superseded.fence, [10], "a pending update is made unable to land (AC-17)")
        XCTAssertEqual(superseded.disable, [])
    }

    func testARefusedEarlierConnectionOfTheSameInstallIsNotFenced() {
        // T22 (R8): its update can never land, so a fence would only cost two identity updates.
        let refused = Self.intent(keys: [10], connectionId: Self.installA, refusal: AppConnect.ConsensusRefusal(code: 10_212, at: Self.at))

        let superseded = PlatformDashConnectDataSource.supersededKeys(
            connectionId: Self.installA, appId: Self.app, snapshot: Self.snapshot(), intents: [refused])

        XCTAssertEqual(superseded.fence, [])
        XCTAssertEqual(superseded.disable, [])
    }
}

// MARK: - T23 (review R5, R12a)

extension PlatformDashConnectDataSourceTests {
    /// R12a / AC-09: after the PIN, a request dated in the future is not
    /// reported as expired, and the stale case keeps its own text.
    func testAFutureDatedRequestAfterThePinIsNotReportedAsExpired() {
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireFreshRequest(age: .fresh))
        XCTAssertThrowsError(try PlatformDashConnectDataSource.requireFreshRequest(age: .uncheckable)) {
            XCTAssertEqual($0 as? DashConnectPlatformError, .requestAgeUncheckable)
        }

        var stale: AppConnect.Refusal?
        XCTAssertThrowsError(try PlatformDashConnectDataSource.requireFreshRequest(age: .stale)) { stale = $0 as? AppConnect.Refusal }
        XCTAssertEqual(stale?.status, .stale)
        XCTAssertTrue(stale?.reason.lowercased().contains("expired") == true, "the stale case still says expired")

        var future: AppConnect.Refusal?
        XCTAssertThrowsError(try PlatformDashConnectDataSource.requireFreshRequest(age: .future)) { future = $0 as? AppConnect.Refusal }
        XCTAssertNotNil(future, "a future-dated request is a typed refusal")
        let text = future?.reason.lowercased() ?? ""
        XCTAssertFalse(text.contains("expired"), text)
        XCTAssertTrue(text.contains("new"), "it asks the app for a new code: \(text)")
        XCTAssertNotEqual(future?.reason, stale?.reason)
        XCTAssertTrue(text.contains("ahead"), "it gives the reason, the request is dated ahead: \(text)")
        XCTAssertTrue(text.contains("device's clock"), "it names the device's clock: \(text)")
    }
}

// MARK: - A keys read behind the wallet copy (T25, AC-15)

extension PlatformDashConnectDataSourceTests {
    private func assertReadBehind(
        copy: [ManagedIdentity.IdentityPublicKeyInfo], proved: [ManagedIdentity.IdentityPublicKeyInfo],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try PlatformDashConnectDataSource.requireKeysNotBehind(copy: copy, proved: proved), file: file, line: line
        ) { error in
            XCTAssertEqual(error as? DashConnectPlatformError, .identityReadBehind, file: file, line: line)
        }
    }

    func testAProvedReadMissingAKeyOfTheCopyIsBehind() {
        assertReadBehind(copy: [Self.keyInfo(0), Self.keyInfo(1)], proved: [Self.keyInfo(0)])
    }

    func testAKeyDisabledInTheCopyButEnabledInTheProvedReadIsBehind() {
        assertReadBehind(
            copy: [Self.keyInfo(0), Self.keyInfo(1, disabledAt: 1_780_000_000_000)],
            proved: [Self.keyInfo(0), Self.keyInfo(1)])
    }

    func testAProvedReadWithANewerKeyIsNotBehind() {
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(0)], proved: [Self.keyInfo(0), Self.keyInfo(2)]))
    }

    func testIdenticalKeysAreNotBehind() {
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(0), Self.keyInfo(1)], proved: [Self.keyInfo(0), Self.keyInfo(1)]))
    }

    func testAKeyDisabledInBothIsNotBehind() {
        let disabled = Self.keyInfo(1, disabledAt: 1_780_000_000_000)
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(0), disabled], proved: [Self.keyInfo(0), disabled]))
    }

    /// Platform raises a key's limits without a new revision: a proved read
    /// with the limits from before the raise is behind the copy.
    func testALowerBudgetOrAnEarlierExpiryThanTheCopyIsBehind() {
        assertReadBehind(
            copy: [Self.keyInfo(1, totalBudget: 2_000, expiresAt: 1_800_000_000_000)],
            proved: [Self.keyInfo(1, totalBudget: 1_000, expiresAt: 1_800_000_000_000)])
        assertReadBehind(
            copy: [Self.keyInfo(1, totalBudget: 1_000, expiresAt: 1_800_000_000_000)],
            proved: [Self.keyInfo(1, totalBudget: 1_000, expiresAt: 1_790_000_000_000)])
    }

    /// The SDK gives an expiry as the bit pattern of an unsigned block time:
    /// one past `Int64.max` is later than any ordinary one, not earlier.
    func testAnExpiryPastInt64MaxIsComparedUnsigned() {
        let farOff = Int64(bitPattern: UInt64(Int64.max) + 10)
        assertReadBehind(
            copy: [Self.keyInfo(1, expiresAt: farOff)], proved: [Self.keyInfo(1, expiresAt: 1_800_000_000_000)])
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(1, expiresAt: 1_800_000_000_000)], proved: [Self.keyInfo(1, expiresAt: farOff)]))
    }

    func testRaisedLimitsInTheProvedReadAreNotBehind() {
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(1, totalBudget: 1_000, expiresAt: 1_790_000_000_000)],
            proved: [Self.keyInfo(1, totalBudget: 2_000, expiresAt: 1_800_000_000_000)]))
    }

    func testAKeyEnabledInTheCopyButDisabledInTheProvedReadIsNotBehind() {
        XCTAssertNoThrow(try PlatformDashConnectDataSource.requireKeysNotBehind(
            copy: [Self.keyInfo(1)], proved: [Self.keyInfo(1, disabledAt: 1_780_000_000_000)]))
    }
}

// MARK: T29 (F11): a whole disconnect through the injected seams

/// A whole `disconnect(id:scope:)` of the data source, with no live SDK: the
/// platform is `DashConnectPlatformPort` (the seam T29 adds, which the data
/// source takes as `platform:` and which stands for the wallet, the SDK and the
/// PIN prompt), and every write goes through the injected `makeWriteExecutor`.
/// The executor here never calls the `submit` it is given, so a write that
/// still builds its own executor would reach the live SDK and fail.
final class DashConnectDisconnectThroughSeamsTests: XCTestCase {
    private static let at = Date(timeIntervalSince1970: 1_773_132_300)
    private static let identity = Data(repeating: 0x01, count: 32)
    private static let app = Data(repeating: 0xA1, count: 32)
    private static let documentId = Data(repeating: 0xDD, count: 32)
    private static let walletIdHex = "wallet"
    /// `"\(walletIdHex) \(scopeKey ?? "") \(endpoint ?? "")"` of the pinned stores.
    private static let scope = "wallet  "

    private static let key = AppConnect.IntendedKey(
        id: 13, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
        data: Data(repeating: 13, count: 20), readOnly: false,
        bound: .singleContract(app), totalBudget: 1000, expiresAt: nil)

    private static func onPlatform(disabledAt: UInt64? = nil, expiresAt: UInt64? = key.expiresAt) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: key.keyType, data: key.data,
            readOnly: key.readOnly, bound: key.bound, boundKnown: true, totalBudget: key.totalBudget,
            expiresAt: expiresAt, disabledAt: disabledAt)
    }

    /// A live key of the wallet's auth shape that no intent names and whose
    /// bound the key store does not hold yet: it is `unplaced` in the plan.
    private static func unknownBoundKey() -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: 14, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: 14, count: 20), readOnly: false, bound: nil, boundKnown: false,
            totalBudget: nil, expiresAt: 1_900_000_000_000, disabledAt: nil)
    }

    /// T44 (J3): a live key of another app or device under `id`, bound to no app.
    private static func foreignKey(_ id: UInt32) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: 0x77, count: 20), readOnly: false, bound: nil, boundKnown: true,
            totalBudget: nil, expiresAt: nil, disabledAt: nil)
    }

    /// The fence key the fake platform derives for `keyId`: not the payload
    /// of the intent's key under that id.
    private static func fencePublicKey(_ keyId: UInt32) -> Data {
        Data([0x02]) + Data(repeating: 0xF0 ^ UInt8(truncatingIfNeeded: keyId), count: 32)
    }

    /// T56 (N1), T59 (P1): another app, whose intent's key id holds the
    /// wallet's turned-off fence.
    private static let otherApp = Data(repeating: 0xB2, count: 32)
    private static let otherAppKey = AppConnect.IntendedKey(
        id: 20, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
        data: Data(repeating: 20, count: 20), readOnly: false,
        bound: .singleContract(otherApp), totalBudget: 1000, expiresAt: nil)

    /// T59 (P1): the key of this app's earlier intent, closed when a later
    /// approval fenced it.
    private static let closedIntentKey = AppConnect.IntendedKey(
        id: 21, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
        data: Data(repeating: 21, count: 20), readOnly: false,
        bound: .singleContract(app), totalBudget: 1000, expiresAt: nil)

    /// The wallet's turned-off fence under `key`'s id.
    private static func turnedOffFence(under key: AppConnect.IntendedKey) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: key.id, purpose: key.purpose, securityLevel: key.securityLevel,
            keyType: .ecdsaSecp256k1, data: fencePublicKey(key.id), readOnly: false, bound: nil,
            boundKnown: true, totalBudget: 1, expiresAt: 1_900_000_000_000, disabledAt: 1_700_000_000_000)
    }

    /// The wallet's fence under the intent's key id: turned off, or live.
    /// `boundKnown` false: the key store does not hold the fence yet. `legacy`: as a wallet from before the fence was the point added it,
    /// ECDSA_HASH160 holding the hash160 and no expiry.
    private static func fence(live: Bool = false, legacy: Bool = false, boundKnown: Bool = true) -> AppConnect.PlatformKey {
        if legacy {
            // swiftlint:disable:next force_try
            let hash = try! KeyExchangeCrypto.hash160(fencePublicKey(key.id))
            return AppConnect.PlatformKey(
                id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: .ecdsaHash160,
                data: hash, readOnly: false, bound: nil, boundKnown: true, totalBudget: 1,
                expiresAt: nil, disabledAt: live ? nil : 1_800_000_000_000)
        }
        return AppConnect.PlatformKey(
            id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: .ecdsaSecp256k1,
            data: fencePublicKey(key.id), readOnly: false, bound: nil, boundKnown: boundKnown, totalBudget: 1,
            expiresAt: 1_900_000_000_000, disabledAt: live ? nil : 1_800_000_000_000)
    }

    /// The identity as read. `disabled`: the disconnect's update landed.
    /// `confirming`: the intent's key never landed, so a landed update shows
    /// the fence that holds its id. `offElsewhere`: the key was turned off
    /// without this wallet's disconnect. `liveFence`: with `confirming`, the
    /// fence under its id is on. `otherAppFenceOff`: the identity holds the
    /// wallet's turned-off fence under the other app's key id.
    /// `closedIntentFenceOff`: the identity holds the wallet's turned-off
    /// fence under the key id of this app's closed intent.
    private static func snapshot(
        disabled: Bool, withUnknownBoundKey: Bool = false, confirming: Bool = false, offElsewhere: Bool = false,
        liveFence: Bool = false, foreignKeyId: UInt32? = nil, otherAppFenceOff: Bool = false,
        closedIntentFenceOff: Bool = false, keyExpiresAt: UInt64? = nil, legacyFence: Bool = false,
        fenceBoundKnown: Bool = true
    ) -> AppConnect.IdentitySnapshot {
        let appKeys: [AppConnect.PlatformKey]
        if confirming {
            appKeys = disabled || liveFence ? [fence(live: liveFence, legacy: legacyFence, boundKnown: fenceBoundKnown)] : []
        } else {
            appKeys = [onPlatform(
                disabledAt: disabled || offElsewhere ? 1_800_000_000_000 : nil, expiresAt: keyExpiresAt ?? key.expiresAt)]
        }
        return AppConnect.IdentitySnapshot(
            identityId: identity, revision: disabled ? 6 : 5,
            keys: appKeys + (withUnknownBoundKey ? [unknownBoundKey()] : [])
                + (foreignKeyId.map { [foreignKey($0)] } ?? [])
                + (otherAppFenceOff ? [turnedOffFence(under: otherAppKey)] : [])
                + (closedIntentFenceOff ? [turnedOffFence(under: closedIntentKey)] : []),
            platformTime: 1_800_000_000_000)
    }

    private static func intent(
        app: Data = app, key: AppConnect.IntendedKey = key, closedAt: Date? = nil,
        responseDocumentId: Data? = documentId, publishStartBlockTimeMs: UInt64? = nil,
        createdAt: Date = Date(timeIntervalSince1970: 0)
    ) -> AppConnect.ConnectionIntent {
        var intent = AppConnect.ConnectionIntent(
            id: UUID(), identityId: identity, appId: app, appLabel: "App", appUrl: "",
            requestHash: Data(repeating: 0xEE, count: 20), connectionId: Data(repeating: 0xC1, count: 32),
            keys: [key], sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: responseDocumentId, responseRemoved: false,
            createdAt: createdAt, closedAt: closedAt)
        intent.publishStartBlockTimeMs = publishStartBlockTimeMs
        return intent
    }

    private final class MemoryIntents: AppConnectIntentStore, @unchecked Sendable {
        private var intents: [AppConnect.ConnectionIntent]
        let canPersist = true
        init(_ intents: [AppConnect.ConnectionIntent]) { self.intents = intents }
        func load() -> [AppConnect.ConnectionIntent] { intents }
        func save(_ intents: [AppConnect.ConnectionIntent]) { self.intents = intents }
        func pinned(toWalletIdHex walletIdHex: String) -> any AppConnectIntentStore { self }
    }

    private final class MemoryRows: DashConnectStore {
        private var rows: [DAppConnection]
        init(_ rows: [DAppConnection]) { self.rows = rows }
        func load() -> [DAppConnection] { rows }
        func save(_ connections: [DAppConnection]) { rows = connections }
        var scopeKey: String? { nil }
        func pinned(toWalletIdHex walletIdHex: String) -> any DashConnectStore { self }
    }

    /// What the executor saw, and whether the identity update, the update
    /// that turns the fences off and the response delete landed: the reads
    /// after them show them. A write whose kind is in `failing` is seen, does
    /// not land and throws a network error (an unknown outcome: `landLate()`
    /// lands the update afterwards); one in `refusing` is seen, does not land
    /// and throws a consensus rejection (a permanent refusal).
    private final class Chain: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var landed = false
        private var fencesOff = false
        private var responseDeleted = false
        private let failing: Set<String>
        private let refusing: Set<String>
        init(failing: Set<String> = [], refusing: Set<String> = []) {
            self.failing = failing
            self.refusing = refusing
        }
        func record(_ write: PlatformWrite) throws {
            let refused = lock.withLock { () -> Bool in
                seen.append(write.kind)
                return refusing.contains(write.kind)
            }
            if refused {
                throw SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
            }
            let fails = lock.withLock { () -> Bool in
                guard !failing.contains(write.kind) else { return true }
                if case .updateKeys = write { landed = true }
                if case .fence = write { fencesOff = true }
                if case .deleteResponse = write { responseDeleted = true }
                return false
            }
            if fails { throw SDKError.networkError("connection lost") }
        }
        /// The identity update that failed with an unknown outcome lands now.
        func landLate() { lock.withLock { landed = true } }
        var kinds: [String] { lock.withLock { seen } }
        var updateLanded: Bool { lock.withLock { landed } }
        var fenceUpdateLanded: Bool { lock.withLock { fencesOff } }
        var responseDeleteLanded: Bool { lock.withLock { responseDeleted } }
    }

    private final class FakePlatform: DashConnectPlatformPort, @unchecked Sendable {
        let chain: Chain
        let response: (documentId: Data, values: AppConnect.ResponseValues)
        /// How many reads after the update landed throw `identityReadBehind`
        /// (`nil`: every one), as a proved read that lags the wallet's copy does.
        let behindReads: Int?
        private let lock = NSLock()
        private var unknownBound: Bool
        private var keyOffElsewhere = false
        private var behindNow = false
        private var reads = 0
        private var authorizations = 0
        private var behindSoFar = 0
        /// The intent's key never landed (see `snapshot(confirming:)`).
        var confirming = false
        /// With `confirming`: an earlier try left the fence on, so the plan's
        /// read shows it live and the identity update turns it off.
        var leftoverFence = false
        /// The fence on the identity is one a wallet from before the fence
        /// was the point added: ECDSA_HASH160.
        var legacyFence = false
        /// Whether the key store holds the fence, so its bound (none) is known.
        var fenceBoundKnown = true
        /// T44 (J3): the identity holds a key of another device under this id.
        var foreignKeyId: UInt32?
        /// The app's key on Platform expires at this block time (ms).
        var keyExpiresAt: UInt64?
        /// T50 (L1): with `confirming`, an earlier try placed the fence and it
        /// was turned off later, so the plan's read shows it turned off.
        var earlierFenceOff = false
        /// T53 (M1): the wallet cannot derive a fence key.
        var fenceHashFails = false
        /// T56 (N1): the identity holds the wallet's turned-off fence under
        /// the other app's key id.
        var otherAppFenceOff = false
        /// T59 (P1): the identity holds the wallet's turned-off fence under
        /// the key id of this app's closed intent.
        var closedIntentFenceOff = false
        /// Whether the next reads show a key of unknown bound.
        var withUnknownBoundKey: Bool {
            get { lock.withLock { unknownBound } }
            set { lock.withLock { unknownBound = newValue } }
        }
        /// Whether the next reads after the update landed throw
        /// `identityReadBehind`, whatever `behindReads` says.
        var readsBehind: Bool {
            get { lock.withLock { behindNow } }
            set { lock.withLock { behindNow = newValue } }
        }
        /// Whether the next reads show the app's key turned off by another device.
        var offElsewhere: Bool {
            get { lock.withLock { keyOffElsewhere } }
            set { lock.withLock { keyOffElsewhere = newValue } }
        }
        /// The lookup finds no response: it never landed, or is not visible yet.
        var responseGone = false
        /// The lookup throws instead of answering.
        var lookupFails = false
        /// Only the first lookup throws; the later ones answer.
        var firstLookupFails = false
        /// The identity read carries no proved block time.
        var withoutPlatformTime = false
        /// The identity read carries this proved block time instead of the fixed one.
        var platformTimeOverride: UInt64?
        private var lookupsMade = 0
        /// How many times a response was looked up.
        var lookupCount: Int { lock.withLock { lookupsMade } }
        var readCount: Int { lock.withLock { reads } }
        /// How many times the PIN was asked for.
        var authorizeCount: Int { lock.withLock { authorizations } }
        init(chain: Chain, response: (documentId: Data, values: AppConnect.ResponseValues), behindReads: Int? = 0, withUnknownBoundKey: Bool = false) {
            self.unknownBound = withUnknownBoundKey
            self.chain = chain
            self.response = response
            self.behindReads = behindReads
        }
        var identityId: Data { DashConnectDisconnectThroughSeamsTests.identity }
        var owners: PlatformDashConnectDataSource.OwnerReader { unreadOwners }

        func authorize() async throws { lock.withLock { authorizations += 1 } }
        func readIdentity() async throws -> AppConnect.IdentitySnapshot {
            lock.withLock { reads += 1 }
            if chain.updateLanded {
                let behind = lock.withLock { () -> Bool in
                    if behindNow { return true }
                    if let behindReads, behindSoFar >= behindReads { return false }
                    behindSoFar += 1
                    return true
                }
                if behind { throw DashConnectPlatformError.identityReadBehind }
            }
            // A fence the identity update added stays on until the update
            // that turns the fences off lands.
            let liveFence = chain.updateLanded ? !(leftoverFence || chain.fenceUpdateLanded) : leftoverFence
            let read = DashConnectDisconnectThroughSeamsTests.snapshot(
                disabled: chain.updateLanded || earlierFenceOff, withUnknownBoundKey: withUnknownBoundKey,
                confirming: confirming,
                offElsewhere: offElsewhere, liveFence: liveFence, foreignKeyId: foreignKeyId,
                otherAppFenceOff: otherAppFenceOff, closedIntentFenceOff: closedIntentFenceOff,
                keyExpiresAt: keyExpiresAt, legacyFence: legacyFence, fenceBoundKnown: fenceBoundKnown)
            guard withoutPlatformTime || platformTimeOverride != nil else { return read }
            return AppConnect.IdentitySnapshot(
                identityId: read.identityId, revision: read.revision, keys: read.keys,
                platformTime: withoutPlatformTime ? nil : platformTimeOverride)
        }
        func fencePublicKey(keyId: UInt32) async throws -> Data {
            if fenceHashFails { throw FenceDerivationFailed() }
            return DashConnectDisconnectThroughSeamsTests.fencePublicKey(keyId)
        }
        func findResponse(requestHash: Data) async throws -> (documentId: Data, values: AppConnect.ResponseValues)? {
            let first = lock.withLock { () -> Bool in
                lookupsMade += 1
                return lookupsMade == 1
            }
            if lookupFails || (firstLookupFails && first) { throw SDKError.networkError("connection lost") }
            return responseGone || chain.responseDeleteLanded ? nil : response
        }
    }

    /// The wallet could not derive a fence key.
    private struct FenceDerivationFailed: Error {}

    private func makeDataSource(
        chain: Chain, intents: any AppConnectIntentStore, rows: MemoryRows, behindReads: Int? = 0,
        withUnknownBoundKey: Bool = false, platform: FakePlatform? = nil, walletIdHex: String = walletIdHex,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> PlatformDashConnectDataSource {
        let intent = intents.load()[0]
        return PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: rows,
            intentStore: intents,
            activeWalletIdHex: { walletIdHex },
            now: { Self.at },
            makeWriteExecutor: { _ in
                AppConnectWriteExecutor(
                    timeout: .milliseconds(100), sleep: { try await Task.sleep(for: $0) }, log: log,
                    submit: { write in try chain.record(write) })
            },
            platform: platform ?? FakePlatform(chain: chain, response: (Self.documentId, intent.response), behindReads: behindReads,
                withUnknownBoundKey: withUnknownBoundKey),
            pauseForLaggingNode: { _ in })
    }

    private func connectedApp(status: ConnectionStatus = .active) -> (MemoryIntents, MemoryRows, AppConnect.ConnectionIntent) {
        let intent = Self.intent()
        let row = DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "", status: status,
            updatedAt: Date(timeIntervalSince1970: 0))
        return (MemoryIntents([intent]), MemoryRows([row]), intent)
    }

    /// AC-17, AC-18: the app's keys are turned off, its intents closed, its
    /// response deleted and its row shown as Disconnected.
    func testAWholeDisconnectClosesTheIntentsDeletesTheResponseAndShowsTheRowDisconnected() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysTurnedOff, 1)
        XCTAssertEqual(result.keysStillLive, 0)
        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the intent is closed")
        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.responseRemoved, true, "the response is marked removed")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the row is refreshed to Disconnected")
    }

    /// AC-12: a disconnect whose response delete did not land leaves the row
    /// Disconnected with the mark; it goes on the first refresh after the
    /// response is recorded removed.
    func testARowDisconnectedWithItsResponseLeftIsMarkedUntilTheResponseIsRecordedRemoved() async throws {
        let chain = Chain(failing: ["deleteResponse"])
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(rows.load().first?.status, .disconnected)
        XCTAssertEqual(rows.load().first?.responseMayRemain, true, "the response may still be on Platform")

        var stored = intents.load()
        let index = try XCTUnwrap(stored.firstIndex { $0.id == intent.id })
        stored[index].responseRemoved = true
        intents.save(stored)
        await dataSource.refreshConnections()

        XCTAssertEqual(rows.load().first?.status, .disconnected)
        XCTAssertEqual(rows.load().first?.responseMayRemain, false, "the mark goes on the first refresh after the removal")
    }

    /// AC-12: a disconnect that deleted the response leaves the row unmarked.
    func testARowDisconnectedWithItsResponseDeletedHasNoMark() async throws {
        let chain = Chain()
        let (intents, rows, _) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(rows.load().first?.status, .disconnected)
        XCTAssertEqual(rows.load().first?.responseMayRemain, false)
    }

    /// T45 (J4, AC-16): a response delete that fails did not land, so the
    /// lookup after it still finds the response and it is not marked removed.
    func testAResponseDeleteThatFailsLeavesTheResponseNotMarkedRemoved() async throws {
        let chain = Chain(failing: ["deleteResponse"])
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(chain.kinds, ["updateKeys", "deleteResponse"])
        XCTAssertEqual(
            intents.load().first { $0.id == intent.id }?.responseRemoved, false, "the response is still on Platform")
    }

    /// A response an earlier disconnect could not delete has no row left to
    /// reach it: the next disconnect on the identity deletes it too.
    func testADisconnectAlsoDeletesTheResponseAnEarlierDisconnectLeft() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let left = Self.intent(app: Self.otherApp, key: Self.otherAppKey, closedAt: Self.at)
        intents.save(intents.load() + [left])
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.responseRemoved, true)
        XCTAssertEqual(intents.load().first { $0.id == left.id }?.responseRemoved, true, "the response left before is gone too")
    }

    // MARK: - A Connections refresh finds late responses (response-publish-lifetime T7)

    /// One refresh of a single stored intent through the seams.
    private struct Refreshed {
        let chain: Chain
        let platform: FakePlatform
        let intents: MemoryIntents
        let intent: AppConnect.ConnectionIntent
        let dataSource: PlatformDashConnectDataSource

        var stored: AppConnect.ConnectionIntent? { intents.load().first { $0.id == intent.id } }
    }

    private func refreshed(
        _ intent: AppConnect.ConnectionIntent, gone: Bool, lookupFails: Bool = false, noPlatformTime: Bool = false,
        keyExpiresAt: UInt64? = nil
    ) async -> Refreshed {
        let chain = Chain()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.keyExpiresAt = keyExpiresAt
        platform.responseGone = gone
        platform.lookupFails = lookupFails
        platform.withoutPlatformTime = noPlatformTime
        let intents = MemoryIntents([intent])
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: MemoryRows([]), platform: platform)
        await dataSource.refreshConnections()
        return Refreshed(chain: chain, platform: platform, intents: intents, intent: intent, dataSource: dataSource)
    }

    private static func closedIntent(start: UInt64?, removed: Bool = false) -> AppConnect.ConnectionIntent {
        var intent = Self.intent(closedAt: at, responseDocumentId: nil, publishStartBlockTimeMs: start)
        intent.responseRemoved = removed
        return intent
    }

    /// AC-05, AC-09: a closed intent whose publish landed gets its document
    /// recorded, with no PIN prompt and no write to Platform.
    func testARefreshRecordsTheResponseOfAClosedIntentWhoseUnresolvedPublishLanded() async {
        let run = await refreshed(Self.closedIntent(start: Self.freshStart), gone: false)

        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
        XCTAssertEqual(run.stored?.responseRemoved, false, "the delete waits for the PIN")
        XCTAssertEqual(run.chain.kinds, [], "no write to Platform")
        XCTAssertEqual(run.platform.authorizeCount, 0, "no PIN prompt")
    }

    /// AC-05: the same for a closed intent with no recorded start.
    func testARefreshRecordsTheResponseOfAClosedIntentWithNoStartRecorded() async {
        let run = await refreshed(Self.closedIntent(start: nil), gone: false)

        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
        XCTAssertEqual(run.stored?.responseRemoved, false)
        XCTAssertEqual(run.chain.kinds, [])
        XCTAssertEqual(run.platform.authorizeCount, 0)
    }

    /// AC-06: a resolved publish and no response: recorded removed, no write.
    func testARefreshRecordsTheResponseRemovedWhenItsPublishIsOlderThanADayAndNoneIsFound() async {
        let run = await refreshed(Self.closedIntent(start: Self.staleStart), gone: true)

        XCTAssertEqual(run.stored?.responseRemoved, true)
        XCTAssertNil(run.stored?.responseDocumentId)
        XCTAssertEqual(run.chain.kinds, [])
        XCTAssertEqual(run.platform.authorizeCount, 0)
    }

    /// AC-06: an intent written before this change (no start) is resolved.
    func testARefreshRecordsTheResponseRemovedWhenNoStartWasRecordedAndNoneIsFound() async {
        let run = await refreshed(Self.closedIntent(start: nil), gone: true)

        XCTAssertEqual(run.stored?.responseRemoved, true)
        XCTAssertEqual(run.chain.kinds, [])
    }

    /// AC-06: once recorded removed, no later refresh looks for it again.
    func testARefreshDoesNotLookAgainForAResponseRecordedRemoved() async {
        let run = await refreshed(Self.closedIntent(start: nil), gone: true)
        let lookups = run.platform.lookupCount
        XCTAssertEqual(lookups, 1, "the first refresh looked it up")

        await run.dataSource.refreshConnections()

        XCTAssertEqual(run.platform.lookupCount, lookups)
    }

    /// A refresh does not look up a closed intent whose document is known
    /// (HashEngineering, #1414): it would learn nothing, and the delete path
    /// of the next disconnect or approval looks it up and deletes it.
    func testARefreshDoesNotLookUpAClosedIntentWhoseDocumentIsKnown() async {
        let run = await refreshed(Self.intent(closedAt: Self.at, responseDocumentId: Self.documentId), gone: true)

        XCTAssertEqual(run.platform.lookupCount, 0, "no lookup is made")
        XCTAssertEqual(run.stored?.responseRemoved, false, "the known document stays tracked")
        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
        XCTAssertEqual(run.chain.kinds, [])
    }

    /// A closed intent already marked removed is not looked up at all.
    func testARefreshDoesNotLookUpAClosedIntentAlreadyMarkedRemoved() async {
        let run = await refreshed(Self.closedIntent(start: Self.freshStart, removed: true), gone: false)

        XCTAssertEqual(run.platform.lookupCount, 0)
        XCTAssertNil(run.stored?.responseDocumentId)
    }

    /// AC-07: an unresolved publish and no response: nothing is decided.
    func testARefreshDecidesNothingWhenNoneIsFoundWhileThePublishIsUnresolved() async {
        let run = await refreshed(Self.closedIntent(start: Self.freshStart), gone: true)

        XCTAssertEqual(run.stored?.responseRemoved, false)
        XCTAssertNil(run.stored?.responseDocumentId)
        XCTAssertEqual(run.chain.kinds, [])
    }

    /// sad section 11: a read without a block time resolves nothing.
    func testARefreshWithoutPlatformTimeRecordsNothingRemoved() async {
        let run = await refreshed(Self.closedIntent(start: nil), gone: true, noPlatformTime: true)

        XCTAssertEqual(run.stored?.responseRemoved, false)
        XCTAssertNil(run.stored?.responseDocumentId)
    }

    /// A lookup that throws writes nothing for that intent.
    func testARefreshWhoseLookupThrowsWritesNothingForTheIntent() async {
        let run = await refreshed(Self.closedIntent(start: nil), gone: true, lookupFails: true)

        XCTAssertEqual(run.platform.lookupCount, 1, "the lookup was tried")
        XCTAssertEqual(run.stored?.responseRemoved, false)
        XCTAssertNil(run.stored?.responseDocumentId)
    }

    /// AC-09: an open intent whose response landed without confirming gets
    /// its document recorded by a refresh run through the injected port.
    func testARefreshThroughThePortRecordsTheResponseOfAnOpenRecentIntent() async {
        let open = Self.intent(responseDocumentId: nil, createdAt: Self.at.addingTimeInterval(-60))
        let run = await refreshed(open, gone: false)

        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
        XCTAssertEqual(run.chain.kinds, [])
        XCTAssertEqual(run.platform.authorizeCount, 0)
    }

    /// An open intent is only ever recorded found: a refresh that finds no
    /// response leaves it not removed, so the next disconnect still looks.
    func testARefreshThatFindsNoResponseOfAnOpenIntentDoesNotRecordItRemoved() async {
        let open = Self.intent(responseDocumentId: nil, createdAt: Self.at.addingTimeInterval(-60))
        let run = await refreshed(open, gone: true)

        XCTAssertEqual(run.platform.lookupCount, 1, "the refresh looked for it")
        XCTAssertEqual(run.stored?.responseRemoved, false)
        XCTAssertNil(run.stored?.closedAt)
    }

    /// Spec section 7: the log counts only documents a refresh found that the
    /// wallet did not know, open and closed intents apart.
    func testTheRefreshCountsOnlyNewlyFoundDocumentsOpenAndClosedApart() {
        let open = Self.intent(responseDocumentId: nil)
        let late = Self.closedIntent(start: Self.freshStart)
        let knownLeft = Self.intent(closedAt: Self.at, responseDocumentId: Self.documentId)
        let absent = Self.closedIntent(start: nil)

        let counts = PlatformDashConnectDataSource.newlyFound(
            [open.id, late.id, knownLeft.id], among: [open, late, knownLeft, absent])

        XCTAssertEqual(counts.open, 1)
        XCTAssertEqual(counts.closed, 1, "the document a failed delete left is not found anew")
    }

    /// The 24 h `createdAt` filter stays for open intents.
    func testARefreshDoesNotLookUpAnOpenIntentOlderThanADay() async {
        let run = await refreshed(Self.intent(responseDocumentId: nil), gone: false)

        XCTAssertEqual(run.platform.lookupCount, 0)
        XCTAssertNil(run.stored?.responseDocumentId)
    }

    /// PastaClaw round 5: an open intent older than a day by the device clock
    /// is still looked up while its publish is unresolved by block time.
    func testARefreshLooksUpAnOpenIntentOlderThanADayWhilePublishIsUnresolved() async {
        let open = Self.intent(responseDocumentId: nil, publishStartBlockTimeMs: Self.freshStart)
        let run = await refreshed(open, gone: false)

        XCTAssertEqual(run.platform.lookupCount, 1)
        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
    }

    /// PastaClaw round 6: an open intent whose keys expired is still looked
    /// up while its publish is unresolved.
    func testARefreshLooksUpAnOpenIntentWhoseKeysExpiredWhilePublishIsUnresolved() async {
        let open = Self.intent(responseDocumentId: nil, publishStartBlockTimeMs: Self.freshStart)
        let run = await refreshed(open, gone: false, keyExpiresAt: 1_700_000_000_000)

        XCTAssertEqual(run.platform.lookupCount, 1)
        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
    }

    /// PastaClaw round 9, CodeRabbit (#1414): a response that landed while
    /// the publish was unresolved is still found by a first refresh after the
    /// window, though the intent's keys expired.
    func testARefreshLooksUpAnOpenIntentWhoseKeysExpiredAfterTheWindow() async {
        let open = Self.intent(
            responseDocumentId: nil, publishStartBlockTimeMs: Self.staleStart, createdAt: Self.at.addingTimeInterval(-60))
        let run = await refreshed(open, gone: false, keyExpiresAt: 1_700_000_000_000)

        XCTAssertEqual(run.platform.lookupCount, 1)
        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
    }

    /// The same for a day-old open intent after the window.
    func testARefreshLooksUpAnOpenIntentOlderThanADayAfterTheWindow() async {
        let open = Self.intent(responseDocumentId: nil, publishStartBlockTimeMs: Self.staleStart)
        let run = await refreshed(open, gone: false)

        XCTAssertEqual(run.platform.lookupCount, 1)
        XCTAssertEqual(run.stored?.responseDocumentId, Self.documentId)
    }

    /// A started publish found absent after the window decides nothing for an
    /// open intent, and the next refresh looks again.
    func testARefreshKeepsLookingForAStartedPublishOfAnOpenIntentAfterTheWindow() async {
        let open = Self.intent(responseDocumentId: nil, publishStartBlockTimeMs: Self.staleStart)
        let run = await refreshed(open, gone: true)
        XCTAssertEqual(run.platform.lookupCount, 1)
        XCTAssertEqual(run.stored?.responseRemoved, false)

        await run.dataSource.refreshConnections()

        XCTAssertEqual(run.platform.lookupCount, 2)
    }

    // MARK: - Response removed has one guarded write point (response-publish-lifetime T4)

    /// A publish started 1000 s before the snapshot's block time: unresolved.
    private static let freshStart: UInt64 = 1_800_000_000_000 - 1_000_000
    /// A publish started more than 48 h before the snapshot's block time: resolved.
    private static let staleStart: UInt64 = 1_800_000_000_000 - 180_000_000

    /// One app disconnected through the seams, with what the test reads back.
    private struct DisconnectedApp {
        let chain: Chain
        let intents: MemoryIntents
        let intent: AppConnect.ConnectionIntent
        let result: DashConnectDisconnectResult
        let rows: MemoryRows
        let platform: FakePlatform
    }

    private func disconnectedApp(
        start: UInt64?, documentId: Data?, gone: Bool, chain: Chain = Chain(), others: [AppConnect.ConnectionIntent] = [],
        lookupFails: Bool = false, firstLookupFails: Bool = false
    ) async throws -> DisconnectedApp {
        let intent = Self.intent(responseDocumentId: documentId, publishStartBlockTimeMs: start)
        let row = DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "", status: .active, updatedAt: Date(timeIntervalSince1970: 0))
        let intents = MemoryIntents([intent] + others)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.responseGone = gone
        platform.lookupFails = lookupFails
        platform.firstLookupFails = firstLookupFails
        let rows = MemoryRows([row])
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)
        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
        return DisconnectedApp(
            chain: chain, intents: intents, intent: intent, result: result, rows: rows, platform: platform)
    }

    private func stored(_ intent: AppConnect.ConnectionIntent, in intents: MemoryIntents) -> AppConnect.ConnectionIntent? {
        intents.load().first { $0.id == intent.id }
    }

    /// AC-03: no response found while the publish is unresolved is not "removed".
    func testADisconnectDoesNotRecordTheResponseRemovedWhenNoneIsFoundWhileItsPublishIsUnresolved() async throws {
        let result = try await disconnectedApp(start: Self.freshStart, documentId: nil, gone: true)

        XCTAssertEqual(stored(result.intent, in: result.intents)?.responseRemoved, false)
        XCTAssertNil(stored(result.intent, in: result.intents)?.responseDocumentId)
    }

    /// AC-03 via the cleanup of the responses left (the same loop the approval runs):
    /// a closed intent of another app, unresolved, none found, stays not removed.
    func testTheCleanupOfResponsesLeftDoesNotRecordAnUnresolvedPublishRemovedWhenNoneIsFound() async throws {
        let left = Self.intent(
            app: Self.otherApp, key: Self.otherAppKey, closedAt: Self.at,
            responseDocumentId: nil, publishStartBlockTimeMs: Self.freshStart)
        let result = try await disconnectedApp(start: nil, documentId: Self.documentId, gone: true, others: [left])

        XCTAssertEqual(stored(left, in: result.intents)?.responseRemoved, false, "the publish may still land")
    }

    /// AC-08 path, unchanged: a start older than 48 h is resolved, so none found means removed.
    func testADisconnectRecordsTheResponseRemovedWhenNoneIsFoundAndThePublishStartedOverADayAgo() async throws {
        let result = try await disconnectedApp(start: Self.staleStart, documentId: nil, gone: true)

        XCTAssertEqual(stored(result.intent, in: result.intents)?.responseRemoved, true)
    }

    /// Unchanged: an intent with no recorded start is never unresolved.
    func testADisconnectRecordsTheResponseRemovedWhenNoneIsFoundAndNoPublishStartIsRecorded() async throws {
        let result = try await disconnectedApp(start: nil, documentId: nil, gone: true)

        XCTAssertEqual(stored(result.intent, in: result.intents)?.responseRemoved, true)
    }

    /// AC-11: found while unresolved, the document is recorded, deleted, and the response recorded removed.
    func testADisconnectRecordsTheDocumentItFindsWhileUnresolvedThenDeletesItAndRecordsItRemoved() async throws {
        let result = try await disconnectedApp(start: Self.freshStart, documentId: nil, gone: false)

        let after = stored(result.intent, in: result.intents)
        XCTAssertEqual(after?.responseDocumentId, Self.documentId, "the found document is recorded")
        XCTAssertEqual(result.chain.kinds, ["updateKeys", "deleteResponse"])
        XCTAssertEqual(after?.responseRemoved, true)
    }

    /// AC-11: the document is recorded before the delete, so a delete that fails keeps it.
    func testAFoundDocumentIsRecordedEvenWhenItsDeleteFails() async throws {
        let result = try await disconnectedApp(
            start: Self.freshStart, documentId: nil, gone: false, chain: Chain(failing: ["deleteResponse"]))

        let after = stored(result.intent, in: result.intents)
        XCTAssertEqual(after?.responseDocumentId, Self.documentId, "recorded before the delete")
        XCTAssertEqual(after?.responseRemoved, false, "the response is still on Platform")
    }

    /// AC-01, AC-04: a known document is deleted and recorded removed, whatever the recorded start.
    func testADisconnectDeletesAKnownResponseAndRecordsItRemovedWhateverItsPublishStart() async throws {
        let result = try await disconnectedApp(start: Self.freshStart, documentId: Self.documentId, gone: false)

        let after = stored(result.intent, in: result.intents)
        XCTAssertEqual(result.chain.kinds, ["updateKeys", "deleteResponse"])
        XCTAssertEqual(after?.responseRemoved, true)
    }

    // MARK: - The disconnect reports a response that may still appear (response-publish-lifetime T6)

    /// AC-02: own app unresolved, response not on Platform: keys off, row Disconnected, the flag is set.
    func testADisconnectOfAnAppWithAnUnresolvedPublishAndNoResponseOnPlatformReportsItMayAppear() async throws {
        let done = try await disconnectedApp(start: Self.freshStart, documentId: nil, gone: true)

        XCTAssertTrue(done.result.responsesMayAppear)
        XCTAssertEqual(done.result.keysTurnedOff, 1, "the keys are turned off")
        XCTAssertEqual(done.rows.load().first?.status, .disconnected)
        XCTAssertEqual(stored(done.intent, in: done.intents)?.responseRemoved, false)
    }

    /// AC-02, AC-03: a lookup that fails says nothing; while the app's publish
    /// is unresolved its response may still appear, so the disconnect says so.
    func testADisconnectWhoseLookupFailsWhileThePublishIsUnresolvedReportsItMayAppear() async throws {
        let done = try await disconnectedApp(
            start: Self.freshStart, documentId: nil, gone: true, lookupFails: true)

        XCTAssertTrue(done.result.responsesMayAppear)
        XCTAssertEqual(done.result.keysTurnedOff, 1)
        XCTAssertEqual(stored(done.intent, in: done.intents)?.responseRemoved, false)
    }

    /// AC-11: a lookup that fails once and then finds the response ends the
    /// unresolved publish: the response is recorded and deleted, with no note.
    func testADisconnectWhoseRetriedLookupFindsTheResponseRecordsAndDeletesIt() async throws {
        let done = try await disconnectedApp(
            start: Self.freshStart, documentId: nil, gone: false, firstLookupFails: true)

        let after = stored(done.intent, in: done.intents)
        XCTAssertEqual(done.platform.lookupCount, 2, "the failed lookup is tried again")
        XCTAssertEqual(done.chain.kinds, ["updateKeys", "deleteResponse"], "the found response is deleted")
        XCTAssertEqual(after?.responseDocumentId, Self.documentId, "the found response is recorded")
        XCTAssertEqual(after?.responseRemoved, true)
        XCTAssertFalse(done.result.responsesMayAppear, "a found and deleted response cannot still appear")
    }

    /// A failed lookup of a resolved publish keeps the result a disconnect returned before.
    func testADisconnectWhoseLookupFailsAfterThePublishResolvedSetsNoFlag() async throws {
        let done = try await disconnectedApp(
            start: Self.staleStart, documentId: nil, gone: true, lookupFails: true)

        XCTAssertFalse(done.result.responsesMayAppear)
        XCTAssertEqual(stored(done.intent, in: done.intents)?.responseRemoved, false, "a failed lookup decides nothing")
    }

    /// AC-02: the note is for the disconnected app only: another app's closed unresolved intent sets no flag.
    func testAnotherAppsUnresolvedPublishDoesNotSetTheFlag() async throws {
        let left = Self.intent(
            app: Self.otherApp, key: Self.otherAppKey, closedAt: Self.at,
            responseDocumentId: nil, publishStartBlockTimeMs: Self.freshStart)
        let done = try await disconnectedApp(start: nil, documentId: Self.documentId, gone: true, others: [left])

        XCTAssertEqual(stored(left, in: done.intents)?.responseRemoved, false, "kept: its publish may still land")
        XCTAssertFalse(done.result.responsesMayAppear)
    }

    /// AC-11: own app unresolved but the response is found: deleted, removed, no flag.
    func testADisconnectThatFindsTheResponseOfAnUnresolvedPublishDeletesItAndSetsNoFlag() async throws {
        let done = try await disconnectedApp(start: Self.freshStart, documentId: nil, gone: false)

        XCTAssertFalse(done.result.responsesMayAppear)
        XCTAssertEqual(stored(done.intent, in: done.intents)?.responseRemoved, true)
        XCTAssertEqual(done.chain.kinds, ["updateKeys", "deleteResponse"])
    }

    /// Keys update refused: the cleanup does not run, so no flag.
    func testADisconnectWhoseKeysUpdateIsRefusedSetsNoFlagEvenWithAnUnresolvedPublish() async throws {
        let done = try await disconnectedApp(
            start: Self.freshStart, documentId: nil, gone: true, chain: Chain(refusing: ["updateKeys"]))

        XCTAssertEqual(done.result.keysStillLive, 1)
        XCTAssertFalse(done.result.responsesMayAppear)
    }

    /// Spec section 3: a delete of a found response that fails is today's best-effort path: no flag.
    func testADeleteOfAFoundResponseThatFailsSetsNoFlag() async throws {
        let done = try await disconnectedApp(
            start: Self.freshStart, documentId: nil, gone: false, chain: Chain(failing: ["deleteResponse"]))

        XCTAssertEqual(stored(done.intent, in: done.intents)?.responseRemoved, false)
        XCTAssertFalse(done.result.responsesMayAppear)
    }

    /// AC-08: no unresolved publish: the result is the one a disconnect returns today.
    func testADisconnectWithNoUnresolvedPublishReturnsTheResultItReturnedBefore() async throws {
        let known = try await disconnectedApp(start: nil, documentId: Self.documentId, gone: false)
        let noStart = try await disconnectedApp(start: nil, documentId: nil, gone: true)
        let stale = try await disconnectedApp(start: Self.staleStart, documentId: nil, gone: true)

        let today = DashConnectDisconnectResult(keysTurnedOff: 1)
        XCTAssertEqual(known.result, today)
        XCTAssertEqual(noStart.result, today)
        XCTAssertEqual(stale.result, today)
        XCTAssertFalse(known.result.responsesMayAppear)
    }

    /// NFR 0 s: a publish of the app is still suspended in its submit; the disconnect returns anyway.
    func testADisconnectReturnsWhileThePublishOfTheAppIsStillSuspended() async throws {
        let intent = Self.intent(responseDocumentId: nil, publishStartBlockTimeMs: Self.freshStart)
        let row = DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "", status: .active, updatedAt: Date(timeIntervalSince1970: 0))
        let intents = MemoryIntents([intent])
        let chain = Chain()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.responseGone = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: MemoryRows([row]), platform: platform)
        let suspended = AppConnectWriteExecutor(
            sleep: { try await Task.sleep(for: $0) }, log: { _ in },
            submit: { _ in try await Task.sleep(for: .seconds(3_600)) })
        let publish = Task {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent, intents: intents, executor: suspended, now: { Self.at },
                platformTime: Self.freshStart,
                createdDocumentId: { nil }, lookUp: { nil })
        }
        defer { publish.cancel() }
        try await Task.sleep(for: .milliseconds(100))

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertTrue(result.responsesMayAppear)
        XCTAssertEqual(result.keysTurnedOff, 1)
    }


    /// F11: the identity update and the response delete are written by the
    /// executor the factory built, never by one the data source builds itself.
    func testADisconnectSendsItsIdentityUpdateAndItsResponseDeleteThroughTheInjectedExecutor() async throws {
        let chain = Chain()
        let (intents, rows, _) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(chain.kinds, ["updateKeys", "deleteResponse"])
    }

    /// T31 (F4, AC-16, AC-19): the read after writes that landed is behind
    /// once; it is read again, and the disconnect finishes.
    func testADisconnectWhoseReadAfterItsWritesIsBehindOnceReadsAgainAndFinishes() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, behindReads: 1)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysTurnedOff, 1)
        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the intent is closed")
        XCTAssertEqual(chain.kinds, ["updateKeys", "deleteResponse"], "the response is deleted")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    /// T31 (F4): the read after the writes is behind every time; the update
    /// landed (the executor said so), so the disconnect does not throw, the
    /// intents are closed, the response deleted and the row kept Disconnected.
    func testADisconnectWhoseReadAfterItsWritesIsAlwaysBehindStillClosesTheIntentsAndDeletesTheResponse() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, behindReads: nil)

        do {
            _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
        } catch {
            XCTFail("the disconnect threw after its writes landed: \(error)")
        }

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the intent is closed")
        XCTAssertEqual(chain.kinds, ["updateKeys", "deleteResponse"], "the response is deleted")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the row is not lost")
    }

    /// T32 (F2, AC-18): a key on the identity whose bound is unknown stays
    /// live, so the app's newest intent is not closed and its row keeps its
    /// status and Disconnect; no row is re-added as Active.
    func testADisconnectWithAKeyOfUnknownBoundDoesNotCloseTheIntentAndKeepsTheRowActive() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, withUnknownBoundKey: true)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysNotChecked, 1)
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the intent stays open while a key's bound is unknown")
        XCTAssertEqual(rows.load().first?.status, .active, "the row keeps its earlier status")
        XCTAssertEqual(rows.load().count, 1)
    }

    /// T32 (AC-18): while the read shows a key of unknown bound, a refresh
    /// keeps the row (status and Disconnect) of an open Disconnected intent;
    /// once none is left, a refresh closes that intent and the row turns
    /// Disconnected.
    func testARefreshKeepsTheRowWhileAKeyOfUnknownBoundRemainsAndClosesTheIntentOnceNoneIsLeft() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: true)
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt)
        XCTAssertEqual(rows.load().first?.status, .active)

        let readsBefore = platform.readCount
        await dataSource.refreshConnections()

        XCTAssertGreaterThan(platform.readCount, readsBefore, "the refresh reads through the injected platform port")
        XCTAssertEqual(rows.load().count, 1, "the row stays while a key's bound is unknown")
        XCTAssertEqual(rows.load().first?.status, .active, "the row keeps its status")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the intent stays open")

        platform.withUnknownBoundKey = false
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the refresh closes the intent")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the row turns Disconnected")
    }

    /// T35 (G1, AC-18): a Confirming connection disconnected while a key of
    /// unknown bound is on the identity keeps its row, with its status and
    /// Disconnect, although the fence now holds its key id.
    func testADisconnectOfAConfirmingConnectionWithAKeyOfUnknownBoundKeepsTheRow() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: true)
        platform.confirming = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysNotChecked, 1)
        XCTAssertTrue(chain.kinds.contains("updateKeys"), "the fence was placed")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the intent stays open while a key's bound is unknown")
        XCTAssertNotNil(intents.load().first { $0.id == intent.id }?.disconnectedAt, "the disconnect marks the intent it ran on")
        XCTAssertEqual(rows.load().count, 1, "the row is not lost")
        XCTAssertEqual(rows.load().first?.status, .confirming, "the row keeps its earlier status")
    }

    /// T35 (G1, AC-18): after such a disconnect a refresh keeps the
    /// Confirming row while the key of unknown bound remains, then closes the
    /// intent and the row turns Disconnected.
    func testARefreshKeepsAFencedConfirmingRowWhileAKeyOfUnknownBoundRemainsThenShowsItDisconnected() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: true)
        platform.confirming = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)
        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        await dataSource.refreshConnections()

        XCTAssertEqual(rows.load().count, 1, "the row stays while a key's bound is unknown")
        XCTAssertEqual(rows.load().first?.status, .confirming)
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt)

        platform.withUnknownBoundKey = false
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the refresh closes the intent")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the row turns Disconnected")
    }

    /// T35 (G5, AC-19): keys turned off from another device are no disconnect
    /// of this wallet: a refresh leaves the intent open and the app no row.
    func testKeysTurnedOffElsewhereLeaveNoRowAndTheIntentOpen() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.offElsewhere = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        await dataSource.refreshConnections()

        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "no disconnect of this wallet closed it")
        XCTAssertTrue(rows.load().isEmpty, "no Disconnected entry for a disconnect made elsewhere")
    }

    /// T35 (G5, AC-14): a key of unknown bound does not keep the row of an
    /// app whose keys were turned off elsewhere Active: no key of it is live.
    /// It keeps the row Confirming, with Disconnect, as the key may be the app's.
    func testAKeyOfUnknownBoundDoesNotKeepTheRowOfAnAppTurnedOffElsewhere() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: true)
        platform.offElsewhere = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        await dataSource.refreshConnections()

        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt)
        XCTAssertNil(rows.load().first { $0.status == .active }, "no Active row with no live key")
        XCTAssertEqual(rows.load().map(\.status), [.confirming], "the row stays while a key's bound is unknown")
    }

    /// T43 (J1, H1, AC-19): a disconnect whose identity update was refused
    /// for good did not land: it leaves the app's live intent unmarked, so
    /// keys later turned off from another device leave no Disconnected entry.
    func testADisconnectWhoseUpdateIsRefusedLeavesItsLiveIntentUnmarkedSoKeysTurnedOffElsewhereLeaveNoRow() async throws {
        let chain = Chain(refusing: ["updateKeys"])
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysStillLive, 1, "the update did not land")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt)
        XCTAssertNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt, "a refused update leaves the live intent unmarked")

        platform.offElsewhere = true
        await dataSource.refreshConnections()

        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "no disconnect of this wallet closed it")
        XCTAssertTrue(rows.load().isEmpty, "no Disconnected entry for keys turned off elsewhere")
    }

    /// T43 (J1, AC-16, AC-19): a disconnect whose identity update has an
    /// unknown outcome (a network error) while the read after still shows the
    /// key live leaves the intent open and marked; once the update lands, a
    /// refresh closes it and the app shows a Disconnected entry.
    func testADisconnectWhoseUpdateHasAnUnknownOutcomeMarksTheIntentSoALateLandingShowsDisconnected() async throws {
        let chain = Chain(failing: ["updateKeys"])
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysStillLive, 1, "the read after still shows the key live")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the intent stays open")
        XCTAssertNotNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt, "an update of unknown outcome marks the intent it carried")

        chain.landLate()
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the refresh closes the intent")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the app shows a Disconnected entry")
    }

    /// T48 (K4, AC-16, AC-19): a Confirming connection's disconnect whose
    /// update (it adds the fence) has an unknown outcome: the fence id marks
    /// the intent, so once the update lands a refresh shows Disconnected.
    func testAConfirmingDisconnectWhoseFenceUpdateHasAnUnknownOutcomeMarksTheIntentSoALateLandingShowsDisconnected()
        async throws {
        let chain = Chain(failing: ["updateKeys"])
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the read after shows no fence yet")
        XCTAssertNotNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt,
            "the update of unknown outcome carried its fence")

        chain.landLate()
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the refresh closes the intent")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the app shows a Disconnected entry")
    }

    /// T43 (J2, AC-14, AC-18): a refused update with a key of unknown bound
    /// on the identity leaves the app's newest intent live and unmarked.
    func testARefusedUpdateWithAKeyOfUnknownBoundLeavesTheNewestLiveIntentUnmarked() async throws {
        let chain = Chain(refusing: ["updateKeys"])
        let (intents, rows, intent) = connectedApp()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: true)
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt)
        XCTAssertNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt, "a refused update leaves the newest live intent unmarked")
    }

    /// T44 (J3, AC-13, AC-19): A «Yappr iOS» is Active, the newer C «Yappr
    /// web» never landed (another key took its id). A disconnect closes C
    /// without the mark, and the Disconnected entry is A's, not C's.
    func testADisconnectClosesAnIntentThatNeverLandedWithoutTheMarkSoTheEntryNamesTheOneThatLanded() async throws {
        let run = try await disconnectAppWithAnIntentThatNeverLanded()
        let (landed, neverLanded, intents, rows) = (run.landed, run.neverLanded, run.intents, run.rows)

        let storedLanded = intents.load().first { $0.id == landed }
        let storedNever = intents.load().first { $0.id == neverLanded }
        XCTAssertEqual(storedLanded?.closedAt, Self.at)
        XCTAssertNotNil(storedLanded?.disconnectedAt, "the intent that landed is marked")
        XCTAssertEqual(storedNever?.closedAt, Self.at, "the intent that never landed is closed")
        XCTAssertNil(storedNever?.disconnectedAt, "and not marked: it never landed")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
        XCTAssertEqual(rows.load().first?.name, "Yappr iOS")
        XCTAssertEqual(rows.load().first?.url, "https://ios.yappr.example")
    }

    /// T48 (K3, AC-18): the same disconnect with a key of unknown bound on the
    /// identity. The intent left open as the app's newest is A, which landed,
    /// never the newer C, which never did: A stays open and marked, so the
    /// row keeps its status, and C is closed unmarked.
    func testWithAKeyOfUnknownBoundTheNewestIntentLeftOpenIsTheOneThatLanded() async throws {
        let run = try await disconnectAppWithAnIntentThatNeverLanded(withUnknownBoundKey: true)
        let (landed, neverLanded, intents, rows) = (run.landed, run.neverLanded, run.intents, run.rows)

        let storedLanded = intents.load().first { $0.id == landed }
        let storedNever = intents.load().first { $0.id == neverLanded }
        XCTAssertNil(storedLanded?.closedAt, "A stays open while a key's bound is unknown")
        XCTAssertNotNil(storedLanded?.disconnectedAt, "and is marked")
        XCTAssertEqual(storedNever?.closedAt, Self.at, "C is closed")
        XCTAssertNil(storedNever?.disconnectedAt, "and not marked")
        XCTAssertEqual(rows.load().first?.name, "Yappr iOS")
    }

    private struct NeverLandedRun {
        let landed: UUID
        let neverLanded: UUID
        let intents: MemoryIntents
        let rows: MemoryRows
    }

    /// A «Yappr iOS» is Active, the newer C «Yappr web» never landed (another
    /// key took its id); the app is disconnected.
    private func disconnectAppWithAnIntentThatNeverLanded(withUnknownBoundKey: Bool = false) async throws
        -> NeverLandedRun {
        let chain = Chain()
        let template = Self.intent()
        let landed = AppConnect.ConnectionIntent(
            id: UUID(), identityId: Self.identity, appId: Self.app, appLabel: "Yappr iOS", appUrl: "https://ios.yappr.example",
            requestHash: template.requestHash, connectionId: template.connectionId, keys: [Self.key],
            sentEncryptionKeyIds: [], disables: [], response: template.response, responseDocumentId: Self.documentId,
            responseRemoved: false, createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
        let neverLanded = AppConnect.ConnectionIntent(
            id: UUID(), identityId: Self.identity, appId: Self.app, appLabel: "Yappr web", appUrl: "https://web.yappr.example",
            requestHash: Data(repeating: 0xEF, count: 20), connectionId: nil,
            keys: [AppConnect.IntendedKey(
                id: 15, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
                data: Data(repeating: 15, count: 20), readOnly: false,
                bound: .singleContract(Self.app), totalBudget: 1000, expiresAt: nil)],
            sentEncryptionKeyIds: [], disables: [], response: template.response, responseDocumentId: nil,
            responseRemoved: true, createdAt: Date(timeIntervalSince1970: 100), closedAt: nil)
        let intents = MemoryIntents([landed, neverLanded])
        let rows = MemoryRows([DAppConnection(
            id: Self.app.toBase58String(), name: "Yappr iOS", url: "https://ios.yappr.example", status: .active,
            updatedAt: Date(timeIntervalSince1970: 0))])
        let platform = FakePlatform(
            chain: chain, response: (Self.documentId, landed.response), withUnknownBoundKey: withUnknownBoundKey)
        platform.foreignKeyId = 15
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
        return NeverLandedRun(landed: landed.id, neverLanded: neverLanded.id, intents: intents, rows: rows)
    }

    /// T42 (H4, G3, AC-17): the update that turns the fence off fails, and
    /// the read after the writes shows the wallet's fence live under the
    /// intent's id: it is a fence left on, not an app key still live.
    func testAFenceTheReadAfterTheWritesShowsLiveIsAFenceLeftOnNotAnAppKey() async throws {
        let chain = Chain(failing: ["fence"])
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(chain.kinds, ["updateKeys", "fence", "deleteResponse"])
        XCTAssertEqual(result.fencesLeftOn, 1, "the wallet's own fence is still on")
        XCTAssertEqual(result.keysStillLive, 0, "no key of the app is live")
        XCTAssertEqual(result.fencesNotPlaced, 0)
    }

    /// A fence left on that the key store does not hold yet is the wallet's
    /// own by its key: it is reported as a fence left on only, not also as a
    /// key the wallet could not tell the app of. A key that is unknown stays
    /// reported. With or without a read after the writes.
    func testAFenceLeftOnThatTheKeyStoreDoesNotHoldIsNotReportedAsAKeyNotChecked() async throws {
        for (withUnknownBoundKey, notChecked) in [(false, 0), (true, 1)] {
            let chain = Chain(failing: ["fence"])
            let (intents, rows, intent) = connectedApp(status: .confirming)
            let platform = FakePlatform(
                chain: chain, response: (Self.documentId, intent.response), withUnknownBoundKey: withUnknownBoundKey)
            platform.confirming = true
            platform.fenceBoundKnown = false
            let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

            let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

            XCTAssertEqual(result.fencesLeftOn, 1)
            XCTAssertEqual(result.keysNotChecked, notChecked)
        }
        // An earlier run left the fence on, and no read after this one works.
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), behindReads: nil)
        platform.confirming = true
        platform.leftoverFence = true
        platform.fenceBoundKnown = false
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysNotChecked, 0)
    }

    /// The fence keys a disconnect adds expire after the block time of the
    /// read it is planned from, with a device clock 60 days behind it.
    func testTheFencesToAddExpireAfterPlatformsTimeNotTheDevices() async throws {
        let platform = FakePlatform(chain: Chain(), response: (Self.documentId, Self.intent().response))
        let read = try await platform.readIdentity()
        let blockTime = try XCTUnwrap(read.platformTime)
        let behind = Date(timeIntervalSince1970: TimeInterval(blockTime) / 1000 - 60 * 24 * 60 * 60)

        let keys = try await PlatformDashConnectDataSource.fenceKeys(
            under: [13, 20], port: platform, platformTime: blockTime, deviceTime: behind)

        XCTAssertEqual(keys.keys.sorted(), [13, 20])
        for (id, key) in keys {
            XCTAssertEqual(key.pubkeyBytes, Self.fencePublicKey(id))
            XCTAssertGreaterThan(try XCTUnwrap(key.expiresAt), blockTime)
            // Within what Platform allows a temporary key from the block that adds it.
            XCTAssertLessThanOrEqual(
                try XCTUnwrap(key.expiresAt), blockTime + UInt64(AppConnect.fenceLifetime * 1000))
        }
    }

    /// T42 (H4, G4, AC-18): with no read after the writes, a run that turned
    /// a leftover fence off is finished, so the app's open intent on another
    /// identity of the wallet is reported.
    func testWithNoReadAfterTheWritesAFinishedRunReportsTheAppsGrantOnAnotherIdentity() async throws {
        let chain = Chain()
        let intent = Self.intent()
        let elsewhere = AppConnect.ConnectionIntent(
            id: UUID(), identityId: Data(repeating: 0x02, count: 32), appId: Self.app, appLabel: "App", appUrl: "",
            requestHash: Data(repeating: 0xEF, count: 20), connectionId: nil, keys: [Self.key],
            sentEncryptionKeyIds: [], disables: [], response: intent.response, responseDocumentId: nil,
            responseRemoved: true, createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
        let intents = MemoryIntents([intent, elsewhere])
        let rows = MemoryRows([DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "", status: .confirming,
            updatedAt: Date(timeIntervalSince1970: 0))])
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response), behindReads: nil)
        platform.confirming = true
        platform.leftoverFence = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        do {
            _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
            XCTFail("the grant on another identity is reported")
        } catch DashConnectPlatformError.grantOnAnotherIdentity {
        }
        XCTAssertEqual(chain.kinds.first, "updateKeys", "the leftover fence was turned off")
        XCTAssertFalse(chain.kinds.contains("fence"), "no fence was added, so none is turned off")
        XCTAssertNotNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt,
            "T47 (K2): the wallet's own fence is no conflict, so the disconnect marks the intent")
    }

    /// T47 (K2, AC-18, AC-19): an earlier disconnect left its fence on under
    /// a Confirming intent's id without marking it. Disconnect again: the
    /// wallet's own fence does not make the intent Never landed, so it is
    /// closed and marked and the row reads Disconnected.
    func testARetriedDisconnectOfAConfirmingIntentWhoseFenceAnEarlierRunLeftOnEndsDisconnected() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        platform.leftoverFence = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at)
        XCTAssertNotNil(intents.load().first { $0.id == intent.id }?.disconnectedAt, "closed and marked")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    /// A fence an earlier build left on is ECDSA_HASH160 holding the hash160
    /// of the same key. It is still the wallet's own: the disconnect turns it
    /// off and ends Disconnected, as with a fence that is the point.
    func testAFenceFromBeforeItWasThePointIsStillTheWalletsOwn() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        platform.leftoverFence = true
        platform.legacyFence = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(chain.kinds.first, "updateKeys", "the leftover fence was turned off")
        XCTAssertFalse(chain.kinds.contains("fence"), "no fence was added, so none is turned off")
        XCTAssertNotNil(intents.load().first { $0.id == intent.id }?.disconnectedAt, "closed and marked")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    /// T50 (L1, AC-18, AC-19): the fence went out and the update that turns
    /// it off failed, and no read after the writes worked. The intent stays
    /// open and marked; once a read shows the wallet's fence under its id a
    /// refresh closes it and the row reads Disconnected.
    func testAFenceLeftOnWithNoReadAfterMarksTheConfirmingIntentSoARefreshShowsDisconnected() async throws {
        let chain = Chain(failing: ["fence"])
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        // Every read after the writes is behind; the refresh's is not.
        platform.readsBehind = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        do {
            _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
            XCTFail("no read shows the run's outcome yet")
        } catch DashConnectPlatformError.identityKeysOutOfDate {
            // «Try again later» (AC-18).
        } catch {
            XCTFail("\(error)")
        }

        XCTAssertEqual(chain.kinds.prefix(2), ["updateKeys", "fence"])
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "no read shows the fence yet")
        XCTAssertNotNil(
            intents.load().first { $0.id == intent.id }?.disconnectedAt, "the fence left on was placed under its id")
        XCTAssertEqual(rows.load().first?.status, .confirming, "the row keeps its status and Disconnect until a read")

        platform.readsBehind = false
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the refresh closes the intent")
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the app shows a Disconnected entry")
    }

    /// T50 (L1, AC-18, AC-19): an earlier run placed the fence and left the
    /// intent unmarked, and the fence was turned off later. Disconnect again:
    /// the wallet's turned-off fence is its own, not another key, so the
    /// intent is closed and marked and the row reads Disconnected.
    func testARetriedDisconnectOfAConfirmingIntentWhoseFenceWasTurnedOffLaterEndsDisconnected() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        platform.earlierFenceOff = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at)
        XCTAssertNotNil(intents.load().first { $0.id == intent.id }?.disconnectedAt, "closed and marked")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    /// T53 (M1, AC-18, AC-19): an earlier try placed the fence under a
    /// Confirming intent's id and it was turned off later, and the wallet
    /// cannot derive the fence key now. The disconnect cannot tell its own
    /// fence from another key, so it stops before the PIN and any write: the
    /// intent and its row stay as they were, and Disconnect can run again.
    func testADisconnectThatCannotDeriveTheOwnFenceStopsBeforeAnyWriteAndKeepsTheConfirmingRow() async {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp(status: .confirming)
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.confirming = true
        platform.earlierFenceOff = true
        platform.fenceHashFails = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        do {
            _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
            XCTFail("the disconnect cannot tell the wallet's fence from another key")
        } catch {
            XCTAssertTrue(error is FenceDerivationFailed, "\(error)")
        }

        XCTAssertEqual(platform.authorizeCount, 0, "no PIN is asked for")
        XCTAssertEqual(chain.kinds, [], "nothing is written")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.closedAt, "the intent stays open")
        XCTAssertNil(intents.load().first { $0.id == intent.id }?.disconnectedAt, "and unmarked")
        XCTAssertEqual(rows.load().first?.status, .confirming, "the row keeps its status and Disconnect")
    }

    /// T56 (N1, AC-16): the wallet cannot derive a fence key, and the
    /// identity holds its turned-off fence under another app's closed
    /// intent. Disconnecting an Active app has no fence to tell apart, so it
    /// goes through.
    func testADisconnectOfAnActiveAppGoesThroughWhenOnlyAnotherAppsTurnedOffFenceCannotBeDerived() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        intents.save(intents.load() + [Self.intent(app: Self.otherApp, key: Self.otherAppKey, closedAt: Self.at)])
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.otherAppFenceOff = true
        platform.fenceHashFails = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysTurnedOff, 1)
        XCTAssertEqual(platform.authorizeCount, 1, "the PIN is asked for once")
        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the intent is closed")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    /// T59 (P1, AC-16): the wallet cannot derive a fence key, and the
    /// identity holds its turned-off fences under this app's closed intent
    /// and under another app's open intent that reads Never landed. Neither
    /// is an open intent of this app that a fence tells apart, so
    /// disconnecting the Active app goes through.
    func testADisconnectGoesThroughWithUnderivableFencesUnderThisAppsClosedAndAnotherAppsOpenIntent() async throws {
        let chain = Chain()
        let (intents, rows, intent) = connectedApp()
        intents.save(intents.load() + [
            Self.intent(key: Self.closedIntentKey, closedAt: Date(timeIntervalSince1970: 1)),
            Self.intent(app: Self.otherApp, key: Self.otherAppKey),
        ])
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.otherAppFenceOff = true
        platform.closedIntentFenceOff = true
        platform.fenceHashFails = true
        let dataSource = makeDataSource(chain: chain, intents: intents, rows: rows, platform: platform)

        let result = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(result.keysTurnedOff, 1)
        XCTAssertEqual(intents.load().first { $0.id == intent.id }?.closedAt, Self.at, "the intent is closed")
        XCTAssertNil(intents.load().first { $0.appId == Self.otherApp }?.closedAt, "the other app's intent stays open")
        XCTAssertEqual(rows.load().first?.status, .disconnected)
    }

    // MARK: T46 (K1): a disconnect split over two identity updates

    /// An identity whose app keys a disconnect turns off over two updates.
    /// Writes land at once, but the reads show only what had landed when
    /// `frozen` was set until `catchUp()`. The second identity update fails
    /// with a network error (`refuseSecond`: a consensus rejection) and does
    /// not land; `landLate()` lands it afterwards.
    private final class SplitPlatform: DashConnectPlatformPort, @unchecked Sendable {
        private let lock = NSLock()
        private let keys: [AppConnect.IntendedKey]
        private var off: Set<UInt32> = []
        private var shown: Set<UInt32>?
        private var updates = 0
        private var failedDisable: [UInt32] = []
        let refuseSecond: Bool

        init(keys: [AppConnect.IntendedKey], refuseSecond: Bool) {
            self.keys = keys
            self.refuseSecond = refuseSecond
        }

        var identityId: Data { DashConnectDisconnectThroughSeamsTests.identity }
        var owners: PlatformDashConnectDataSource.OwnerReader { unreadOwners }

        func authorize() async throws {}
        /// The reads stop showing new writes.
        func freeze() { lock.withLock { shown = off } }
        func catchUp() { lock.withLock { shown = nil } }
        func landLate() { lock.withLock { off.formUnion(failedDisable) } }
        func submit(_ write: PlatformWrite) throws {
            guard case .updateKeys(_, let disable) = write else { return }
            let second = lock.withLock { () -> Bool in
                updates += 1
                guard updates == 2 else { off.formUnion(disable); return false }
                failedDisable = disable
                return true
            }
            guard second else { return }
            if refuseSecond {
                throw SDKError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")
            }
            throw SDKError.networkError("connection lost")
        }
        func readIdentity() async throws -> AppConnect.IdentitySnapshot {
            let disabled = lock.withLock { shown ?? off }
            return AppConnect.IdentitySnapshot(
                identityId: identityId, revision: 5 + UInt64(disabled.count), keys: keys.map { key in
                    AppConnect.PlatformKey(
                        id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: key.keyType,
                        data: key.data, readOnly: key.readOnly, bound: key.bound, boundKnown: true,
                        totalBudget: key.totalBudget, expiresAt: key.expiresAt,
                        disabledAt: disabled.contains(key.id) ? 1_800_000_000_000 : nil)
                }, platformTime: 1_800_000_000_000)
        }
        func fencePublicKey(keyId: UInt32) async throws -> Data {
            DashConnectDisconnectThroughSeamsTests.fencePublicKey(keyId)
        }
        func findResponse(requestHash: Data) async throws -> (documentId: Data, values: AppConnect.ResponseValues)? {
            nil
        }
    }

    private static func appKey(_ id: UInt32) -> AppConnect.IntendedKey {
        AppConnect.IntendedKey(
            id: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: UInt8(id), count: 20), readOnly: false,
            bound: .singleContract(app), totalBudget: 1000, expiresAt: nil)
    }

    private struct Split {
        let dataSource: PlatformDashConnectDataSource
        let platform: SplitPlatform
        let intents: MemoryIntents
        let rows: MemoryRows
        let older: UUID
        let newer: UUID
    }

    /// A, the older intent, holds the keys of the first update; B, the newer,
    /// the one key of the second.
    private func splitDisconnect(refuseSecond: Bool) -> Split {
        let template = Self.intent()
        let olderKeys = (1 ... UInt32(AppConnect.maxKeysDisabledPerUpdate)).map(Self.appKey)
        let newerKey = Self.appKey(UInt32(AppConnect.maxKeysDisabledPerUpdate + 1))
        func intent(_ keys: [AppConnect.IntendedKey], createdAt: TimeInterval, hash: UInt8)
            -> AppConnect.ConnectionIntent {
            AppConnect.ConnectionIntent(
                id: UUID(), identityId: Self.identity, appId: Self.app, appLabel: "App", appUrl: "",
                requestHash: Data(repeating: hash, count: 20), connectionId: template.connectionId, keys: keys,
                sentEncryptionKeyIds: [], disables: [], response: template.response, responseDocumentId: nil,
                responseRemoved: true, createdAt: Date(timeIntervalSince1970: createdAt), closedAt: nil)
        }
        let older = intent(olderKeys, createdAt: 0, hash: 0xE1)
        let newer = intent([newerKey], createdAt: 100, hash: 0xE2)
        let intents = MemoryIntents([older, newer])
        let rows = MemoryRows([DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "", status: .active,
            updatedAt: Date(timeIntervalSince1970: 0))])
        let platform = SplitPlatform(keys: olderKeys + [newerKey], refuseSecond: refuseSecond)
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: rows,
            intentStore: intents,
            activeWalletIdHex: { Self.walletIdHex },
            now: { Self.at },
            makeWriteExecutor: { _ in
                AppConnectWriteExecutor(
                    timeout: .milliseconds(100), sleep: { try await Task.sleep(for: $0) }, log: { _ in },
                    submit: { write in try platform.submit(write) })
            },
            platform: platform,
            pauseForLaggingNode: { _ in })
        return Split(
            dataSource: dataSource, platform: platform, intents: intents, rows: rows, older: older.id, newer: newer.id)
    }

    /// T46 (K1, AC-16, AC-19): the first update lands, the second has an
    /// unknown outcome, and the read after still shows every key live. Both
    /// intents may have been turned off, so both are marked and stay open;
    /// once the second update lands and the reads catch up, a refresh closes
    /// them and the app shows a Disconnected entry.
    func testAStoppedSplitDisconnectMarksTheIntentOfItsDoneUpdateSoTheEntryShowsOnceReadsCatchUp() async throws {
        let split = splitDisconnect(refuseSecond: false)
        let (dataSource, platform, intents, rows) = (split.dataSource, split.platform, split.intents, split.rows)
        let (older, newer) = (split.older, split.newer)
        platform.freeze()

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertNil(intents.load().first { $0.id == older }?.closedAt, "the read after still shows its keys live")
        XCTAssertNotNil(intents.load().first { $0.id == older }?.disconnectedAt, "the done update carried its keys")
        XCTAssertNotNil(
            intents.load().first { $0.id == newer }?.disconnectedAt, "the update of unknown outcome carried its key")

        platform.landLate()
        platform.catchUp()
        await dataSource.refreshConnections()

        XCTAssertEqual(intents.load().first { $0.id == older }?.closedAt, Self.at)
        XCTAssertEqual(intents.load().first { $0.id == newer }?.closedAt, Self.at)
        XCTAssertEqual(rows.load().first?.status, .disconnected, "the app shows a Disconnected entry")
    }

    /// T46 (K1, AC-16, AC-19): the first update lands, the second is refused.
    /// The intent of the done update is marked; the one whose only key the
    /// refused update carried stays live and unmarked.
    func testAStoppedSplitDisconnectWhoseSecondUpdateIsRefusedMarksOnlyTheIntentOfTheDoneUpdate() async throws {
        let split = splitDisconnect(refuseSecond: true)
        let (dataSource, platform, intents) = (split.dataSource, split.platform, split.intents)
        let (older, newer) = (split.older, split.newer)
        platform.freeze()

        _ = try await dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertNotNil(intents.load().first { $0.id == older }?.disconnectedAt, "the done update carried its keys")
        XCTAssertNil(intents.load().first { $0.id == newer }?.disconnectedAt, "the refused update did not land")

        platform.catchUp()
        await dataSource.refreshConnections()

        XCTAssertEqual(
            intents.load().first { $0.id == older }?.closedAt, Self.at, "its keys are off: the refresh closes it")
        XCTAssertNil(intents.load().first { $0.id == newer }?.closedAt, "its key is still live")
    }
}

/// A submit the test holds and lets end, with the executor's log lines it saw.
private final class HeldSubmit: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var released: Result<Void, Error>?
    private var lines: [String] = []

    func wait() async throws {
        try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
            let ready = lock.withLock { () -> Result<Void, Error>? in
                if let released { return released }
                continuation = next
                return nil
            }
            if let ready { next.resume(with: ready) }
        }
    }

    func end(_ result: Result<Void, Error>) {
        let next = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            released = result
            defer { continuation = nil }
            return continuation
        }
        next?.resume(with: result)
    }

    func log(_ line: String) { lock.withLock { lines.append(line) } }
    var logged: [String] { lock.withLock { lines } }
    func didLog(_ part: String) -> Bool { logged.contains { $0.contains(part) } }
}

private struct SubmitEndedBadly: Error {}

/// Platform's refusal of a publish: a consensus rejection, the one failure
/// that ends a publish for good.
private let publishRefusal = SDKError.consensusRejection(
    PlatformConsensusError(code: 10_212, kind: .basic), "rendered text")

/// The lifecycle of a response across the seams: a publish that times out, the disconnect, the late landing,
/// the next signed operation and a restart. The approval itself needs the live SDK, so its
/// steps are composed from `publishAndRecord`, `disconnect` and `refreshConnections`.
extension DashConnectDisconnectThroughSeamsTests {
    private static let window: UInt64 = 172_800_000

    private struct Lifetime {
        let defaults: UserDefaults
        let intents: UserDefaultsAppConnectIntentStore
        let intent: AppConnect.ConnectionIntent
        let chain: Chain
        let platform: FakePlatform
        let rows: MemoryRows
        let held: HeldSubmit
        let dataSource: PlatformDashConnectDataSource
    }

    private func userDefaults() -> UserDefaults {
        let suite = "ResponsePublishLifetimeEndToEnd.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func intentStore(_ defaults: UserDefaults, _ wallet: String) -> UserDefaultsAppConnectIntentStore {
        UserDefaultsAppConnectIntentStore(defaults: defaults, scope: .key { wallet })
    }

    private func lifetime(
        defaults: UserDefaults? = nil, wallet: String = walletIdHex, intent: AppConnect.ConnectionIntent? = nil,
        known: [AppConnect.ConnectionIntent] = []
    ) -> Lifetime {
        let defaults = defaults ?? userDefaults()
        let intent = intent ?? Self.intent(responseDocumentId: nil)
        let intents = intentStore(defaults, wallet)
        intents.save([intent] + known)
        let chain = Chain()
        let platform = FakePlatform(chain: chain, response: (Self.documentId, intent.response))
        platform.responseGone = true
        let held = HeldSubmit()
        let rows = MemoryRows([
            DAppConnection(
                id: Self.app.toBase58String(), name: "App", url: "", status: .active, updatedAt: Date(timeIntervalSince1970: 0))
        ])
        let dataSource = makeDataSource(
            chain: chain, intents: intents, rows: rows, platform: platform, walletIdHex: wallet, log: { held.log($0) })
        return Lifetime(
            defaults: defaults, intents: intents, intent: intent, chain: chain, platform: platform, rows: rows,
            held: held, dataSource: dataSource)
    }

    /// The approval's publish: its submit is held and its timer fires at once, so it times out.
    private func publishThatTimesOut(
        _ life: Lifetime, intent: AppConnect.ConnectionIntent? = nil, intents: (any AppConnectIntentStore)? = nil,
        start: UInt64 = freshStart
    ) async {
        let held = life.held
        let executor = AppConnectWriteExecutor(
            sleep: { _ in }, log: { held.log($0) }, submit: { _ in try await held.wait() })
        do {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent ?? life.intent, intents: intents ?? life.intents, executor: executor, now: { Self.at },
                platformTime: start, createdDocumentId: { Self.documentId }, lookUp: { nil })
            XCTFail("a publish nobody can find is not delivered")
        } catch {
            XCTAssertTrue(error is AppConnectWriteTimedOut, "\(error)")
        }
    }

    private func eventually(_ what: String, _ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    private func current(_ life: Lifetime) -> AppConnect.ConnectionIntent? {
        intentStore(life.defaults, Self.walletIdHex).load().first { $0.id == life.intent.id }
    }

    private func refreshAt(_ life: Lifetime, time: UInt64) async {
        life.platform.platformTimeOverride = time
        await life.dataSource.refreshConnections()
    }

    /// Critical flow 1: approve, time out, disconnect, late landing found by a refresh, next signed operation.
    func testEndToEndATimedOutPublishIsFoundLateAndDeletedByTheNextSignedOperation() async throws {
        let life = lifetime()
        await publishThatTimesOut(life)

        let first = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertTrue(first.responsesMayAppear, "the user is told the response may still appear")
        XCTAssertEqual(first.keysTurnedOff, 1)
        XCTAssertEqual(life.chain.kinds, ["updateKeys"], "no response delete is sent for a document nobody knows")
        XCTAssertEqual(current(life)?.responseRemoved, false, "AC-03: not recorded removed while the publish is unresolved")
        XCTAssertNil(current(life)?.responseDocumentId)
        XCTAssertEqual(life.rows.load().first?.status, .disconnected)
        XCTAssertEqual(life.rows.load().first?.responseMayRemain, true)

        life.held.end(.success(()))
        await eventually("the late submit is seen") { life.held.didLog("late submitted") }
        XCTAssertNil(current(life)?.responseDocumentId, "a late submit records nothing; a read decides")
        life.platform.responseGone = false
        await life.dataSource.refreshConnections()
        XCTAssertEqual(current(life)?.responseDocumentId, Self.documentId, "AC-05: the refresh records it")
        XCTAssertEqual(current(life)?.responseRemoved, false)

        _ = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertEqual(life.chain.kinds.filter { $0 == "deleteResponse" }.count, 1, "AC-04: the next operation deletes it")
        XCTAssertEqual(current(life)?.responseRemoved, true)
    }

    /// AC-07: the app was closed during the publish; the stored start keeps it unresolved for 48 hours.
    func testEndToEndAPublishStaysUnresolvedAfterARestartForTheWindowThenItsResponseIsRecordedRemoved() async throws {
        let life = lifetime()
        await publishThatTimesOut(life, start: 1_800_000_000_000)
        _ = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        // A restart: a new store over the same defaults and a new data source, with the closed intent in it.
        let reloaded = intentStore(life.defaults, Self.walletIdHex)
        XCTAssertEqual(reloaded.load().first?.publishStartBlockTimeMs, 1_800_000_000_000)
        let restarted = Lifetime(
            defaults: life.defaults, intents: reloaded, intent: life.intent, chain: life.chain,
            platform: life.platform, rows: life.rows, held: life.held,
            dataSource: makeDataSource(
                chain: life.chain, intents: reloaded, rows: life.rows, platform: life.platform))

        await refreshAt(restarted, time: 1_800_000_000_000 + Self.window - 1)
        XCTAssertEqual(current(restarted)?.responseRemoved, false, "just under 48 hours: still unresolved")
        XCTAssertGreaterThan(life.platform.lookupCount, 0, "the refresh looked for the response")

        await refreshAt(restarted, time: 1_800_000_000_000 + Self.window)
        XCTAssertEqual(current(restarted)?.responseRemoved, true, "48 hours on, none found: removed")
        life.held.end(.failure(SubmitEndedBadly()))
    }

    /// AC-09: the connection shows Not delivered after the publish timed out;
    /// once a refresh finds the response that landed late, it shows Active.
    func testEndToEndARefreshThatFindsTheLateResponseTurnsANotDeliveredRowActive() async throws {
        let life = lifetime(intent: Self.intent(responseDocumentId: nil, createdAt: Self.at.addingTimeInterval(-60)))
        await publishThatTimesOut(life)
        await life.dataSource.refreshConnections()
        XCTAssertEqual(life.rows.load().first?.status, .undelivered)

        life.platform.responseGone = false
        await life.dataSource.refreshConnections()

        XCTAssertEqual(current(life)?.responseDocumentId, Self.documentId)
        XCTAssertEqual(life.rows.load().first?.status, .active)
        XCTAssertEqual(life.platform.authorizeCount, 0, "no PIN prompt")
        life.held.end(.failure(SubmitEndedBadly()))
    }

    /// AC-07: the app was closed during the publish; after the restart a
    /// disconnect still treats the publish as unresolved.
    func testEndToEndADisconnectAfterARestartKeepsTheResponseThatMayStillAppear() async throws {
        let life = lifetime()
        await publishThatTimesOut(life)

        // A restart: a new store over the same defaults and a new data source.
        let reloaded = intentStore(life.defaults, Self.walletIdHex)
        let restarted = makeDataSource(chain: life.chain, intents: reloaded, rows: life.rows, platform: life.platform)

        let result = try await restarted.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertTrue(result.responsesMayAppear)
        XCTAssertEqual(result.keysTurnedOff, 1)
        let stored = reloaded.load().first { $0.id == life.intent.id }
        XCTAssertEqual(stored?.responseRemoved, false)
        XCTAssertNotNil(stored?.closedAt)
        XCTAssertEqual(life.rows.load().first?.responseMayRemain, true)
        life.held.end(.failure(SubmitEndedBadly()))
    }

    /// NFR 0 values: no key, document or identity value in a log line the executor received in the flow.
    func testEndToEndNoLogLineOfTheFlowNamesAnIdentityDocumentOrKeyValue() async throws {
        let life = lifetime()
        await publishThatTimesOut(life)
        _ = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)
        life.held.end(.success(()))
        await eventually("the late submit is seen") { life.held.didLog("late submitted") }
        life.platform.responseGone = false
        _ = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        // DWLogger lines are not captured: CocoaLumberjack is not importable by the test target and
        // production code has no sink. What the executor's injected `log` received is checked.
        let lines = life.held.logged
        XCTAssertTrue(life.held.didLog("late submitted"), "the executor's lines are captured")
        let secrets = [Self.identity, Self.documentId, Self.app, Self.key.data, Data(repeating: 0xEE, count: 20)]
        for secret in secrets {
            let forms = [secret.map { String(format: "%02x", $0) }.joined(), secret.toBase58String(), secret.base64EncodedString()]
            for form in forms {
                XCTAssertFalse(lines.contains { $0.localizedCaseInsensitiveContains(form) }, "a log line holds \(form)")
            }
        }
    }

    /// Edge: the late submit fails after the disconnect; a late outcome is not acted on, so the intent waits
    /// out the window, then a refresh removes it.
    func testEndToEndALateFailureLeavesTheResponseNotRemovedUntilTheWindowHasPassed() async throws {
        let life = lifetime()
        await publishThatTimesOut(life)
        _ = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        life.held.end(.failure(SubmitEndedBadly()))
        await eventually("the late failure is seen") { life.held.didLog("late failed") }

        await refreshAt(life, time: Self.freshStart + Self.window - 1)
        XCTAssertEqual(current(life)?.responseRemoved, false)
        XCTAssertNil(current(life)?.responseDocumentId)
        await refreshAt(life, time: Self.freshStart + Self.window)
        XCTAssertEqual(current(life)?.responseRemoved, true)
    }

    /// Architecture review of #1414: a publish Platform refused leaves nothing that may still appear, so
    /// the disconnect gives no note and records the response removed.
    func testEndToEndADisconnectAfterAPublishThatFailedForGoodGivesNoNote() async throws {
        let life = lifetime()
        let executor = AppConnectWriteExecutor(
            sleep: { _ in try await Task.sleep(for: .seconds(1_000_000)) }, log: { _ in },
            submit: { _ in throw publishRefusal })
        _ = try? await PlatformDashConnectDataSource.publishAndRecord(
            life.intent, intents: life.intents, executor: executor, now: { Self.at },
            platformTime: Self.freshStart, createdDocumentId: { nil }, lookUp: { nil })

        let result = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertFalse(result.responsesMayAppear, "no note")
        XCTAssertEqual(current(life)?.responseRemoved, true)
        XCTAssertEqual(life.rows.load().first?.responseMayRemain, false)
    }

    /// Edge: two apps, one unresolved; the disconnect of the other app gives no note and keeps the mark.
    func testEndToEndADisconnectOfOneAppLeavesTheUnresolvedPublishOfAnotherAppMarked() async throws {
        let unresolved = Self.intent(
            app: Self.otherApp, key: Self.otherAppKey, closedAt: Self.at, responseDocumentId: nil)
        let life = lifetime(intent: Self.intent(responseDocumentId: Self.documentId), known: [unresolved])
        await publishThatTimesOut(life, intent: unresolved)

        let result = try await life.dataSource.disconnect(id: Self.app.toBase58String(), scope: Self.scope)

        XCTAssertFalse(result.responsesMayAppear, "no note for the app disconnected")
        let kept = life.intents.load().first { $0.id == unresolved.id }
        XCTAssertEqual(kept?.responseRemoved, false, "the unresolved publish keeps its mark")
        XCTAssertEqual(kept?.publishStartBlockTimeMs, Self.freshStart)
        XCTAssertTrue(AppConnect.isPublishUnresolved(try XCTUnwrap(kept), platformTime: Self.freshStart + 1_000))
        life.held.end(.failure(SubmitEndedBadly()))
    }
}

/// The owners of contracts and contract groups, read from Platform and
/// remembered for the app's run: a known owner is never read again, and a
/// read that fails leaves the owner unknown, to be read again.
final class AppConnectOwnerMemoryTests: XCTestCase {
    private static let contract = Data(repeating: 0xC1, count: 32)
    private static let group = Data(repeating: 0xC2, count: 32)
    private static let owner = Data(repeating: 0x0A, count: 32)

    /// Counts reads per id and answers with what the test sets.
    private final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var counts: [Data: Int] = [:]
        var answer: (Data) throws -> [String: Any] = { _ in [:] }

        func read(_ id: Data) throws -> [String: Any] {
            lock.lock()
            counts[id, default: 0] += 1
            let answer = self.answer
            lock.unlock()
            return try answer(id)
        }

        func count(_ id: Data) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return counts[id] ?? 0
        }
    }

    private func owners(
        _ memory: PlatformDashConnectDataSource.OwnerMemory, _ reads: Reads, network: String = "testnet",
        contracts: Set<Data> = [contract], groups: Set<Data> = []
    ) async -> [Data: Data] {
        await memory.owners(
            contracts: contracts, groups: groups, network: network,
            readContract: { try reads.read($0) }, readGroup: { try reads.read($0) })
    }

    func testAKnownOwnerIsNeverReadAgain() async {
        let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
        reads.answer = { _ in ["ownerId": Self.owner.toBase58String(), "adminIds": [Any]()] }
        let first = await owners(memory, reads, groups: [Self.group])
        let second = await owners(memory, reads, groups: [Self.group])
        XCTAssertEqual(first, [Self.contract: Self.owner, Self.group: Self.owner])
        XCTAssertEqual(second, first)
        XCTAssertEqual(reads.count(Self.contract), 1)
        XCTAssertEqual(reads.count(Self.group), 1)
    }

    func testAContractOwnerIsReadFromEitherOwnerField() async {
        let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
        reads.answer = { _ in ["$ownerId": Self.owner.toBase58String()] }
        let known = await owners(memory, reads)
        XCTAssertEqual(known, [Self.contract: Self.owner])
    }

    func testAnOwnerThatCouldNotBeReadStaysUnknownAndIsReadAgain() async {
        let failures: [(String, (Data) throws -> [String: Any])] = [
            ("network error", { _ in throw SDKError.timeout("slow") }),
            ("not found", { _ in throw SDKError.notFound("behind") }),
            ("no readable owner", { _ in ["ownerId": 7] }),
        ]
        for (name, failure) in failures {
            let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
            reads.answer = failure
            let unknown = await owners(memory, reads, groups: [Self.group])
            XCTAssertEqual(unknown, [:], name)
            reads.answer = { _ in ["ownerId": Self.owner.toBase58String(), "adminIds": [Any]()] }
            let known = await owners(memory, reads, groups: [Self.group])
            XCTAssertEqual(known, [Self.contract: Self.owner, Self.group: Self.owner], name)
            XCTAssertEqual(reads.count(Self.contract), 2, name)
            XCTAssertEqual(reads.count(Self.group), 2, name)
        }
    }

    func testAnOwnerKnownOnOneNetworkIsReadAgainOnAnother() async {
        let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
        reads.answer = { _ in ["ownerId": Self.owner.toBase58String(), "adminIds": [Any]()] }
        _ = await owners(memory, reads, network: "testnet")
        _ = await owners(memory, reads, network: "mainnet")
        XCTAssertEqual(reads.count(Self.contract), 2)
    }

    /// "devnet" is not one chain: an owner known on one devnet is read again
    /// on a devnet of another name, or of the same name at another endpoint.
    func testAnOwnerKnownOnOneDevnetIsReadAgainOnAnotherNameOrEndpoint() async {
        let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
        reads.answer = { _ in ["ownerId": Self.owner.toBase58String(), "adminIds": [Any]()] }
        let scope = PlatformDashConnectDataSource.ownerScope
        for network in [
            scope("dashconnect.connections.v1.devnet-alpha.ab12", "https://alpha.example:1443"),
            scope("dashconnect.connections.v1.devnet-beta.ab12", "https://alpha.example:1443"),
            scope("dashconnect.connections.v1.devnet-alpha.ab12", "https://other.example:1443"),
        ] {
            _ = await owners(memory, reads, network: network)
        }
        XCTAssertEqual(reads.count(Self.contract), 3)
        _ = await owners(memory, reads, network: scope("dashconnect.connections.v1.devnet-alpha.ab12", "https://alpha.example:1443"))
        XCTAssertEqual(reads.count(Self.contract), 3, "the same devnet at the same endpoint reads no owner again")
        XCTAssertEqual(scope("dashconnect.connections.v1.testnet.ab12", nil), scope("dashconnect.connections.v1.testnet.ab12", nil))
    }

    /// A contract group's admins may add their own contracts to it, so a
    /// group with admins, or whose admins the read does not show, has no
    /// single owner: it is remembered as administered, not as its owner's.
    func testAGroupWithAdminsHasNoSingleOwner() async {
        let admin = Data(repeating: 0x0B, count: 32).toBase58String()
        for (name, admins, expected) in [
            ("admins", [admin] as [Any]?, AppConnect.administeredGroupOwnerId),
            ("admins not shown", nil, AppConnect.administeredGroupOwnerId),
            ("no admins", [], Self.owner),
        ] {
            let memory = PlatformDashConnectDataSource.OwnerMemory(), reads = Reads()
            reads.answer = { id in
                var info: [String: Any] = ["ownerId": Self.owner.toBase58String()]
                if id == Self.group, let admins { info["adminIds"] = admins }
                return info
            }
            let known = await owners(memory, reads, groups: [Self.group])
            XCTAssertEqual(known, [Self.contract: Self.owner, Self.group: expected], name)
        }
    }
}


/// An owner reader whose every read fails: no owner is known.
private let unreadOwners = PlatformDashConnectDataSource.OwnerReader(
    network: "testnet", memory: .init(),
    readContract: { _ in throw SDKError.timeout("unread") },
    readGroup: { _ in throw SDKError.timeout("unread") })

/// A Connections refresh and a disconnect, through the platform port, read
/// the owners they need and place, turn off and report unrecorded keys by
/// the ones they know (spec AC-01…AC-12 of app-connect-owner-attribution).
final class AppConnectOwnersThroughSeamsTests: XCTestCase {
    private static let at = Date(timeIntervalSince1970: 1_773_132_300)
    private static let identity = Data(repeating: 0x01, count: 32)
    private static let app = Data(repeating: 0xA1, count: 32)
    private static let otherApp = Data(repeating: 0xA2, count: 32)
    private static let sibling = Data(repeating: 0xC1, count: 32)
    private static let sibling2 = Data(repeating: 0xC3, count: 32)
    private static let group = Data(repeating: 0xC2, count: 32)
    private static let owner = Data(repeating: 0x0A, count: 32)
    private static let otherOwner = Data(repeating: 0x0B, count: 32)

    private static func key(_ id: UInt32, bound: AppConnect.StoredBound?, boundKnown: Bool = true) -> AppConnect.PlatformKey {
        AppConnect.PlatformKey(
            id: id, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: UInt8(id), count: 20), readOnly: false,
            bound: boundKnown ? bound : nil, boundKnown: boundKnown,
            totalBudget: 1000, expiresAt: 1_900_000_000_000, disabledAt: nil)
    }

    private static func on(_ contract: Data, _ id: UInt32 = 20) -> AppConnect.PlatformKey {
        key(id, bound: .singleContract(contract))
    }

    private static func intent(_ key: AppConnect.PlatformKey, app: Data = app) -> AppConnect.ConnectionIntent {
        AppConnect.ConnectionIntent(
            id: UUID(), identityId: identity, appId: app, appLabel: "App", appUrl: "",
            requestHash: Data(repeating: 0xEE, count: 20), connectionId: nil,
            keys: [AppConnect.IntendedKey(
                id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: key.keyType, data: key.data,
                readOnly: false, bound: key.bound, totalBudget: key.totalBudget, expiresAt: key.expiresAt)],
            sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: nil, responseRemoved: true, createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
    }

    /// Counts owner reads per id; an id in `failing` fails, any other reads
    /// as its entry in `owners`, or as `owner`.
    private final class Reader: @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [Data: Int] = [:]
        var failing: Set<Data> = []
        /// Ids whose reads fail this many more times, then read.
        var failingTimes: [Data: Int] = [:]
        var owners: [Data: Data] = [:]
        /// Groups that read with an admin; any other reads with none.
        var administered: Set<Data> = []

        func read(_ id: Data) throws -> [String: Any] {
            try lock.withLock {
                reads[id, default: 0] += 1
                if failing.contains(id) { throw SDKError.timeout("slow") }
                if let left = failingTimes[id], left > 0 {
                    failingTimes[id] = left - 1
                    throw SDKError.timeout("slow")
                }
                return [
                    "ownerId": (owners[id] ?? AppConnectOwnersThroughSeamsTests.owner).toBase58String(),
                    "adminIds": administered.contains(id) ? [Data(repeating: 0x0B, count: 32).toBase58String()] as [Any] : [] as [Any],
                ]
            }
        }

        func count(_ id: Data) -> Int { lock.withLock { reads[id] ?? 0 } }
        var total: Int { lock.withLock { reads.values.reduce(0, +) } }
    }

    /// The identity's keys; an identity update the executor lands turns the
    /// keys it disables off. `disabled` is every key id submitted to be
    /// turned off.
    private final class Platform: DashConnectPlatformPort, @unchecked Sendable {
        private let lock = NSLock()
        private var keys: [AppConnect.PlatformKey]
        private var revision: UInt64 = 5
        private var submitted: [UInt32] = []
        /// Keys that land with the next identity update, as a grant from
        /// another device would during the disconnect.
        var landing: [AppConnect.PlatformKey] = []
        let reader: Reader
        let memory = PlatformDashConnectDataSource.OwnerMemory()

        init(keys: [AppConnect.PlatformKey], reader: Reader) {
            self.keys = keys
            self.reader = reader
        }

        var identityId: Data { AppConnectOwnersThroughSeamsTests.identity }
        var owners: PlatformDashConnectDataSource.OwnerReader {
            let reader = reader
            return .init(network: "testnet", memory: memory, readContract: { try reader.read($0) }, readGroup: { try reader.read($0) })
        }
        var disabled: [UInt32] { lock.withLock { submitted } }

        func submit(_ write: PlatformWrite) {
            guard case .updateKeys(_, let disable) = write else { return }
            lock.withLock {
                submitted += disable
                revision += 1
                keys = keys.map { key in
                    guard disable.contains(key.id) else { return key }
                    return AppConnect.PlatformKey(
                        id: key.id, purpose: key.purpose, securityLevel: key.securityLevel, keyType: key.keyType,
                        data: key.data, readOnly: key.readOnly, bound: key.bound, boundKnown: key.boundKnown,
                        totalBudget: key.totalBudget, expiresAt: key.expiresAt, disabledAt: 1_800_000_000_000)
                } + landing
                landing = []
            }
        }

        func authorize() async throws {}
        func readIdentity() async throws -> AppConnect.IdentitySnapshot {
            lock.withLock {
                AppConnect.IdentitySnapshot(identityId: identityId, revision: revision, keys: keys, platformTime: 1_800_000_000_000)
            }
        }
        func fencePublicKey(keyId: UInt32) async throws -> Data { Data([0x02]) + Data(repeating: 0xF0, count: 32) }
        func findResponse(requestHash: Data) async throws -> (documentId: Data, values: AppConnect.ResponseValues)? { nil }
    }

    private final class MemoryIntents: AppConnectIntentStore, @unchecked Sendable {
        private var intents: [AppConnect.ConnectionIntent]
        let canPersist = true
        /// The store holds intents of every identity it could not read.
        var hasUnreadable = false
        init(_ intents: [AppConnect.ConnectionIntent]) { self.intents = intents }
        func load() -> [AppConnect.ConnectionIntent] { intents }
        func save(_ intents: [AppConnect.ConnectionIntent]) { self.intents = intents }
        func hasUnreadableRows(identityId: Data) -> Bool { hasUnreadable }
        func pinned(toWalletIdHex walletIdHex: String) -> any AppConnectIntentStore { self }
    }

    private final class MemoryRows: DashConnectStore {
        private var rows: [DAppConnection] = []
        func load() -> [DAppConnection] { rows }
        func save(_ connections: [DAppConnection]) { rows = connections }
        var scopeKey: String? { nil }
        func pinned(toWalletIdHex walletIdHex: String) -> any DashConnectStore { self }
    }

    private struct Harness {
        let dataSource: PlatformDashConnectDataSource
        let platform: Platform
        let rows: MemoryRows
        let intents: MemoryIntents

        /// The ids of the stored rows.
        var rowIds: Set<Data> { Set(rows.load().compactMap { Data.identifier(fromBase58: $0.id) }) }

        func refresh() async { await dataSource.refreshConnections() }

        func disconnect(_ appId: Data) async throws -> DashConnectDisconnectResult {
            await refresh()
            return try await dataSource.disconnect(id: appId.toBase58String(), scope: "wallet  ")
        }
    }

    private func harness(
        _ keys: [AppConnect.PlatformKey], _ intents: [AppConnect.ConnectionIntent], reader: Reader = Reader()
    ) -> Harness {
        let platform = Platform(keys: keys, reader: reader)
        let rows = MemoryRows()
        let stored = MemoryIntents(intents)
        let dataSource = PlatformDashConnectDataSource(
            supportedNetwork: .testnet,
            store: rows,
            intentStore: stored,
            activeWalletIdHex: { "wallet" },
            now: { Self.at },
            makeWriteExecutor: { _ in
                AppConnectWriteExecutor(
                    timeout: .milliseconds(100), sleep: { try await Task.sleep(for: $0) }, log: { _ in },
                    submit: { write in platform.submit(write) })
            },
            platform: platform,
            pauseForLaggingNode: { _ in })
        return Harness(dataSource: dataSource, platform: platform, rows: rows, intents: stored)
    }

    // MARK: Refresh

    /// AC-03, AC-05: an unread owner keeps the key on its own row; once a
    /// later refresh reads it as the app's owner, the key is the app's and no
    /// row is named by Y. The app's owner is not read again.
    func testARefreshShowsASiblingKeyUnderTheAppOnceItsOwnerIsRead() async {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        reader.failing = [Self.sibling]
        let h = harness([own, Self.on(Self.sibling)], [Self.intent(own)], reader: reader)
        await h.refresh()
        XCTAssertEqual(h.rowIds, [Self.app, Self.sibling], "AC-05: a separate row while the owner is unknown")
        reader.failing = []
        await h.refresh()
        XCTAssertEqual(h.rowIds, [Self.app], "AC-03: no row named by Y")
        XCTAssertEqual(h.rows.load().first?.seenOn, [Self.identity.toBase58String()], "the key shows under the app")
        XCTAssertEqual(reader.count(Self.app), 1, "a known owner is not read again")
        XCTAssertEqual(reader.count(Self.sibling), 2, "an unread owner is read again")
    }

    /// AC-10: with no intent here, keys of one owner keep their own rows,
    /// and no owner is read.
    func testWithoutAnIntentKeysOfOneOwnerKeepTheirOwnRowsAndNoOwnerIsRead() async {
        let reader = Reader()
        let h = harness([Self.on(Self.sibling, 20), Self.on(Self.sibling2, 21)], [], reader: reader)
        await h.refresh()
        XCTAssertEqual(h.rowIds, [Self.sibling, Self.sibling2])
        XCTAssertEqual(reader.total, 0)
    }

    /// A Disconnected row stays while the identity has intents the store
    /// could not read: one of them may be its disconnect. With every intent
    /// read and none of the app's, the row goes.
    func testADisconnectedRowStaysWhileTheIdentityHasAnUnreadableIntent() async {
        let row = DAppConnection(
            id: Self.app.toBase58String(), name: "App", url: "app.example", status: .disconnected,
            updatedAt: Date(timeIntervalSince1970: 1))
        let h = harness([], [])
        h.rows.save([row])
        h.intents.hasUnreadable = true
        await h.refresh()
        XCTAssertEqual(h.rows.load().map(\.status), [.disconnected])

        h.intents.hasUnreadable = false
        await h.refresh()
        XCTAssertEqual(h.rows.load(), [])
    }

    func testNoUnrecordedKeyReadsNoOwner() async {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        let h = harness([own], [Self.intent(own)], reader: reader)
        await h.refresh()
        XCTAssertEqual(reader.total, 0)
    }

    // MARK: Disconnect

    /// AC-01, AC-02: a key of the app's owner on a sibling contract, a
    /// document type of it or a contract group is turned off with the app's
    /// keys and counted; nothing is reported left.
    func testADisconnectTurnsOffAndCountsAKeyOfTheAppsOwner() async throws {
        let own = Self.on(Self.app, 10)
        for (name, stray) in [
            ("contract", Self.on(Self.sibling)),
            ("document type", Self.key(20, bound: .documentType(contractId: Self.sibling, name: "note"))),
            ("contract group", Self.key(20, bound: .contractGroup(Self.group))),
        ] {
            let h = harness([own, stray], [Self.intent(own)])
            let result = try await h.disconnect(Self.app)
            XCTAssertEqual(Set(h.platform.disabled), [10, 20], name)
            XCTAssertEqual(result.keysTurnedOff, 2, name)
            XCTAssertEqual([result.keysStillLive, result.keysNotChecked, result.keysNotAttributable], [0, 0, 0], name)
        }
    }

    /// A key of the app's owner that lands during the update is told from
    /// the read after it, as the rows are: it is reported as still on, and
    /// the app keeps the row a second disconnect needs.
    func testAKeyThatLandsDuringTheUpdateIsReportedAsStillOn() async throws {
        let own = Self.on(Self.app, 10)
        let h = harness([own], [Self.intent(own)])
        h.platform.landing = [Self.on(Self.sibling, 30)]
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysTurnedOff, result.keysStillLive, result.keysNotChecked], [1, 1, 0])
        XCTAssertEqual(h.rowIds, [Self.app])
    }

    /// AC-18: a key of unknown bound that lands during the update keeps the
    /// app's intent open, as one the plan's read showed would: the row keeps
    /// its status and its Disconnect, and the key is reported unchecked.
    func testAKeyOfUnknownBoundThatLandsDuringTheUpdateKeepsTheRow() async throws {
        let own = Self.on(Self.app, 10)
        let h = harness([own], [Self.intent(own)])
        h.platform.landing = [Self.key(20, bound: nil, boundKnown: false)]
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysTurnedOff, result.keysNotChecked], [1, 1])
        let row = h.rows.load().first { $0.id == Self.app.toBase58String() }
        XCTAssertNotNil(row, "the row is not lost")
        XCTAssertNotEqual(row?.status, .disconnected, "the row keeps its Disconnect while a key's bound is unknown")
    }

    /// An owner that could not be read before the update and reads after it
    /// places the key with the app for the rows and the result alike: the
    /// key is still on, not unchecked, and the app keeps its row.
    func testAnOwnerReadAfterTheUpdateDecidesTheRowsAndTheResultAlike() async throws {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        // The refresh, the plan and the plan after the PIN fail; the read
        // after the update reads.
        reader.failingTimes = [Self.sibling: 3]
        let h = harness([own, Self.on(Self.sibling)], [Self.intent(own)], reader: reader)
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysStillLive, result.keysNotChecked, result.keysNotAttributable], [1, 0, 0])
        XCTAssertEqual(h.rowIds, [Self.app], "the key shows under the app, not on its own row")
    }

    /// A key on a contract group of the app's owner whose admins may add
    /// their own contracts to it may be another developer's app: it is not
    /// turned off, and the result says it may be another app's.
    func testAKeyOnAGroupWithAdminsIsNotAttributedByOwner() async throws {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        reader.administered = [Self.group]
        let h = harness([own, Self.key(20, bound: .contractGroup(Self.group))], [Self.intent(own)], reader: reader)
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysTurnedOff, result.keysNotChecked, result.keysNotAttributable], [1, 0, 1])
    }

    /// AC-04, AC-11, AC-12: the disconnect still turns off the app's keys,
    /// leaves the key that could not be checked on, and reports it.
    func testAKeyThatCouldNotBeCheckedStaysOnAndIsReported() async throws {
        let own = Self.on(Self.app, 10)
        let z = Self.intent(Self.on(Self.otherApp, 11), app: Self.otherApp)
        let cases: [(String, [AppConnect.PlatformKey], [AppConnect.ConnectionIntent], Set<Data>)] = [
            ("AC-04 owner unread", [own, Self.on(Self.sibling)], [Self.intent(own)], [Self.sibling]),
            ("AC-11 unplaced", [own, Self.key(20, bound: nil, boundKnown: false)], [Self.intent(own)], []),
            ("AC-12 another app's owner unread", [own, Self.on(Self.otherApp, 11), Self.on(Self.sibling)], [Self.intent(own), z], [Self.otherApp]),
        ]
        for (name, keys, intents, failing) in cases {
            let reader = Reader()
            reader.failing = failing
            let h = harness(keys, intents, reader: reader)
            let result = try await h.disconnect(Self.app)
            XCTAssertEqual(h.platform.disabled, [10], name)
            XCTAssertEqual(result.keysTurnedOff, 1, name)
            XCTAssertEqual(result.keysNotChecked, 1, name)
        }
    }

    /// AC-06: a key of another owner is never submitted, and its row stays.
    func testAKeyOfAnotherOwnerIsNeverTurnedOffAndItsRowStays() async throws {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        reader.owners = [Self.sibling: Self.otherOwner]
        let h = harness([own, Self.on(Self.sibling)], [Self.intent(own)], reader: reader)
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysTurnedOff, result.keysNotChecked, result.keysNotAttributable], [1, 0, 0])
        XCTAssertTrue(h.rowIds.contains(Self.sibling), "W's row stays")
    }

    /// AC-07: with two apps of one owner here, a key on a third contract of
    /// that owner is left on and reported as not attributable.
    func testAKeyTwoAppsOfOneOwnerMayHoldIsLeftOnAndReported() async throws {
        let own = Self.on(Self.app, 10)
        let z = Self.intent(Self.on(Self.otherApp, 11), app: Self.otherApp)
        let h = harness([own, Self.on(Self.otherApp, 11), Self.on(Self.sibling)], [Self.intent(own), z])
        let result = try await h.disconnect(Self.app)
        XCTAssertEqual(h.platform.disabled, [10])
        XCTAssertEqual([result.keysNotChecked, result.keysNotAttributable], [0, 1])
        XCTAssertTrue(h.rowIds.contains(Self.sibling), "the key stays on its own row")
    }

    /// AC-10: with no intent here, a disconnect of one row turns off only
    /// its key, reads no owner, and the other row stays.
    func testWithoutAnIntentADisconnectOfOneRowTurnsOffOnlyItsKey() async throws {
        let reader = Reader()
        let h = harness([Self.on(Self.sibling, 20), Self.on(Self.sibling2, 21)], [], reader: reader)
        let result = try await h.disconnect(Self.sibling)
        XCTAssertEqual(h.platform.disabled, [20])
        XCTAssertEqual(result.keysTurnedOff, 1)
        XCTAssertEqual(h.rowIds, [Self.sibling2])
        XCTAssertEqual(reader.total, 0, "no owner decides anything without an intent")
    }

    /// The row the user saw for Y because its owner could not be read: its
    /// disconnect turns off Y's key once the owner reads as the app's, and
    /// reads no owner for it.
    func testARowShownForAnUnreadOwnerStillTurnsOffItsKey() async throws {
        let own = Self.on(Self.app, 10)
        let reader = Reader()
        reader.failing = [Self.sibling]
        let h = harness([own, Self.on(Self.sibling)], [Self.intent(own)], reader: reader)
        await h.refresh()
        XCTAssertTrue(h.rowIds.contains(Self.sibling))
        reader.failing = []
        let result = try await h.dataSource.disconnect(id: Self.sibling.toBase58String(), scope: "wallet  ")
        XCTAssertEqual(h.platform.disabled, [20])
        XCTAssertEqual(result.keysTurnedOff, 1)
    }
}

// MARK: - The publish start (response-publish-lifetime, T5)

/// `publishAndRecord` through the real intent store of a wallet (UserDefaults),
/// an executor whose timer fires at once and a submit the test releases.
final class AppConnectPublishLifetimeTests: XCTestCase {
    private static let at = Date(timeIntervalSince1970: 1_773_132_300)
    private static let identity = Data(repeating: 0x01, count: 32)
    private static let documentId = Data(repeating: 0xDD, count: 32)
    private static let start: UInt64 = 1_800_000_000_000
    private static let walletA = "wallet-a"

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "AppConnectPublishLifetimeTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func store(_ wallet: String) -> UserDefaultsAppConnectIntentStore {
        UserDefaultsAppConnectIntentStore(defaults: defaults, scope: .key { wallet })
    }

    private static func intent() -> AppConnect.ConnectionIntent {
        AppConnect.ConnectionIntent(
            id: UUID(), identityId: identity, appId: Data(repeating: 0xA1, count: 32), appLabel: "App", appUrl: "",
            requestHash: Data(repeating: 0xEE, count: 20), connectionId: Data(repeating: 0xC1, count: 32),
            keys: [], sentEncryptionKeyIds: [], disables: [],
            response: AppConnect.ResponseValues(
                appEphemeralPubKeyHash: "ee", walletEphemeralPubKey: "02", encryptedPayload: "00"),
            responseDocumentId: nil, responseRemoved: false,
            createdAt: Date(timeIntervalSince1970: 0), closedAt: nil)
    }

    private struct SubmitFailed: Error {}

    /// A submit the test lets end, with an error or without.
    private final class Release: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var released: Result<Void, Error>?
        private var lines: [String] = []

        func wait() async throws {
            try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
                let ready = lock.withLock { () -> Result<Void, Error>? in
                    if let released { return released }
                    continuation = next
                    return nil
                }
                if let ready { next.resume(with: ready) }
            }
        }

        func end(_ result: Result<Void, Error>) {
            let next = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                released = result
                defer { continuation = nil }
                return continuation
            }
            next?.resume(with: result)
        }

        func log(_ line: String) { lock.withLock { lines.append(line) } }
        func logged(_ part: String) -> Bool { lock.withLock { lines.contains { $0.contains(part) } } }
    }

    /// The timer fires at once, so a submit that waits on `release` times out.
    private static func executor(release: Release) -> AppConnectWriteExecutor {
        AppConnectWriteExecutor(
            sleep: { _ in }, log: { release.log($0) }, submit: { _ in try await release.wait() })
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0 ..< 200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    /// Publishes `intent` on wallet A with a submit that times out; returns
    /// once the publish call itself has thrown its timeout.
    private func publishThatTimesOut(
        _ intent: AppConnect.ConnectionIntent,
        in intents: any AppConnectIntentStore,
        release: Release,
        platformTime: UInt64? = start
    ) async {
        let executor = Self.executor(release: release)
        do {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent, intents: intents, executor: executor, now: { Self.at },
                platformTime: platformTime, createdDocumentId: { Self.documentId }, lookUp: { nil })
            XCTFail("a publish nobody can find is not delivered")
        } catch {
            XCTAssertTrue(error is AppConnectWriteTimedOut, "\(error)")
        }
    }

    // MARK: The start is recorded before the submit (AC-07)

    func testThePublishStartIsOnTheIntentBeforeTheSubmitRuns() async throws {
        let intent = Self.intent()
        let intents = store(Self.walletA)
        intents.save([intent])
        let seen = Seen()
        let executor = AppConnectWriteExecutor(
            sleep: { _ in try await Task.sleep(for: .seconds(1_000_000)) }, log: { _ in },
            submit: { _ in seen.set(intents.load().first?.publishStartBlockTimeMs) })

        try await PlatformDashConnectDataSource.publishAndRecord(
            intent, intents: intents, executor: executor, now: { Self.at },
            platformTime: Self.start, createdDocumentId: { Self.documentId }, lookUp: { nil })

        XCTAssertEqual(seen.value, Self.start, "the start is persisted when the submit begins")
        XCTAssertEqual(intents.load().first?.publishStartBlockTimeMs, Self.start)
        XCTAssertEqual(intents.load().first?.responseDocumentId, Self.documentId)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: UInt64?
        func set(_ value: UInt64?) { lock.withLock { stored = value } }
        var value: UInt64? { lock.withLock { stored } }
    }

    func testNoPublishStartIsRecordedWhenTheApprovalHasNoPlatformTime() async throws {
        let intent = Self.intent()
        let intents = store(Self.walletA)
        intents.save([intent])

        try await PlatformDashConnectDataSource.publishAndRecord(
            intent, intents: intents, executor: AppConnectWriteExecutor(
                sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: { _ in }),
            now: { Self.at }, platformTime: nil, createdDocumentId: { Self.documentId }, lookUp: { nil })

        XCTAssertNil(intents.load().first?.publishStartBlockTimeMs)
    }

    /// AC-03, AC-07: the start is the block time of the read after landing;
    /// without one, of the read the intent was made from; without that one
    /// either (a fence read again), of the approval's first read, which
    /// always has one: the start is never missing.
    func testThePublishStartFallsBackToTheApprovalReadWhenTheReadAfterLandingHasNoBlockTime() {
        let start: (UInt64?, UInt64?, UInt64) -> UInt64 =
            PlatformDashConnectDataSource.publishStart(afterLanding:intentRead:approvalRead:)

        XCTAssertEqual(
            start(Self.start, Self.start - 5_000, Self.start - 9_000), Self.start, "the read after landing wins")
        XCTAssertEqual(start(nil, Self.start - 5_000, Self.start - 9_000), Self.start - 5_000)
        XCTAssertEqual(
            start(nil, nil, Self.start - 9_000), Self.start - 9_000,
            "after a fence's read with no block time, the approval's first read")
    }

    func testThePublishStaysUnresolvedWhenTheStoreIsReloadedAfterATimeout() async throws {
        let intent = Self.intent()
        let intents = store(Self.walletA)
        intents.save([intent])
        let release = Release()
        await publishThatTimesOut(intent, in: intents, release: release)

        let reloaded = try XCTUnwrap(store(Self.walletA).load().first)

        XCTAssertEqual(reloaded.publishStartBlockTimeMs, Self.start)
        XCTAssertTrue(AppConnect.isPublishUnresolved(reloaded, platformTime: Self.start + 3_600_000))
        release.end(.failure(SubmitFailed()))
    }

    // MARK: A publish that failed for good (architecture review of #1414)

    /// Publishes `intent` on wallet A with a submit that throws `error` at
    /// once, before the timer (which never fires) ends the race.
    private func publishThatFails(
        _ intent: AppConnect.ConnectionIntent, in intents: any AppConnectIntentStore, with error: Error
    ) async {
        let executor = AppConnectWriteExecutor(
            sleep: { _ in try await Task.sleep(for: .seconds(1_000_000)) }, log: { _ in },
            submit: { _ in throw error })
        do {
            try await PlatformDashConnectDataSource.publishAndRecord(
                intent, intents: intents, executor: executor, now: { Self.at },
                platformTime: Self.start, createdDocumentId: { nil }, lookUp: { nil })
            XCTFail("a failed publish nobody can find is not delivered")
        } catch {}
    }

    /// A consensus rejection is Platform's verdict on the publish: nothing
    /// can land, so the start is cleared and a lookup that finds nothing
    /// decides.
    func testAPublishThatFailedForGoodClearsItsStart() async throws {
        let intent = Self.intent()
        let intents = store(Self.walletA)
        intents.save([intent])

        await publishThatFails(intent, in: intents, with: publishRefusal)

        let stored = try XCTUnwrap(intents.load().first)
        XCTAssertNil(stored.publishStartBlockTimeMs)
        XCTAssertFalse(AppConnect.isPublishUnresolved(stored, platformTime: Self.start + 1))
    }

    /// An unconfirmed result may still land, and an error with no verdict
    /// says nothing of what Platform did: the start stays (PastaClaw round 5).
    func testAPublishWithAnUnconfirmedResultOrAnUnknownErrorKeepsItsStart() async throws {
        for error: Error in [
            SDKError.stateTransitionResultUnconfirmed("lost acknowledgement"),
            PlatformWalletError.transactionBroadcastUnconfirmed("lost acknowledgement"),
            SubmitFailed(),
        ] {
            let intent = Self.intent()
            let intents = store(Self.walletA)
            intents.save([intent])

            await publishThatFails(intent, in: intents, with: error)

            let stored = try XCTUnwrap(intents.load().first)
            XCTAssertEqual(stored.publishStartBlockTimeMs, Self.start, "\(error)")
            XCTAssertTrue(AppConnect.isPublishUnresolved(stored, platformTime: Self.start + 1), "\(error)")
        }
    }

    func testOnlyAConsensusRejectionIsAFailureForGood() {
        let failedForGood = PlatformDashConnectDataSource.publishFailedForGood
        XCTAssertTrue(failedForGood(.failed(publishRefusal)))
        XCTAssertTrue(failedForGood(.failed(
            PlatformWalletError.consensusRejection(PlatformConsensusError(code: 10_212, kind: .basic), "rendered text"))))
        XCTAssertFalse(failedForGood(.failed(SubmitFailed())), "an error with no verdict may have been accepted")
        XCTAssertFalse(failedForGood(.failed(SDKError.stateTransitionResultUnconfirmed("x"))))
        XCTAssertFalse(failedForGood(.failed(PlatformWalletError.transactionBroadcastUnconfirmed("x"))))
        XCTAssertFalse(failedForGood(.failed(CancellationError())), "the submit may still be running")
        XCTAssertFalse(failedForGood(.timedOut))
        XCTAssertFalse(failedForGood(.submitted))
    }

    /// A late outcome is only logged: the publish stays unresolved until a
    /// read finds the response or the window passes.
    func testALateSubmitRecordsNothing() async throws {
        let intent = Self.intent()
        let intents = store(Self.walletA)
        intents.save([intent])
        let release = Release()
        await publishThatTimesOut(intent, in: intents, release: release)

        release.end(.success(()))

        await waitUntil("the late submit is seen") { release.logged("late submitted") }
        let stored = try XCTUnwrap(intents.load().first)
        XCTAssertNil(stored.responseDocumentId)
        XCTAssertTrue(AppConnect.isPublishUnresolved(stored, platformTime: Self.start + 3_600_000))
    }

    /// A store whose `load` number `wipeAfterLoad` after `arm` reads, then
    /// starts a wipe of every DashConnect key on another thread and gives it
    /// a moment to finish before it returns what it read: the wipe falls
    /// between that read and the save that follows it.
    private final class WipedDuringLoad: AppConnectIntentStore, @unchecked Sendable {
        let store: UserDefaultsAppConnectIntentStore
        private let defaults: UserDefaults
        private let lock = NSLock()
        private var loadsToWipe: Int?
        /// Signalled once the wipe has run.
        let wiped = DispatchSemaphore(value: 0)
        private let wipeEnded = DispatchSemaphore(value: 0)

        init(defaults: UserDefaults, scopeKey: String) {
            self.defaults = defaults
            store = UserDefaultsAppConnectIntentStore(defaults: defaults, scope: .key { scopeKey })
        }

        func arm(wipeAfterLoad count: Int) { lock.withLock { loadsToWipe = count } }

        var canPersist: Bool { store.canPersist }
        func hasUnreadableRows(identityId: Data) -> Bool { store.hasUnreadableRows(identityId: identityId) }
        func save(_ intents: [AppConnect.ConnectionIntent]) { store.save(intents) }
        func pinned(toWalletIdHex walletIdHex: String) -> any AppConnectIntentStore { self }

        func load() -> [AppConnect.ConnectionIntent] {
            let wipeNow = lock.withLock { () -> Bool in
                guard let left = loadsToWipe else { return false }
                loadsToWipe = left > 1 ? left - 1 : nil
                return left == 1
            }
            let read = store.load()
            if wipeNow {
                let defaults = defaults
                let wiped = wiped
                let wipeEnded = wipeEnded
                DispatchQueue.global().async {
                    DashConnectStores.removeAllWallets(in: defaults)
                    wipeEnded.signal()
                    wiped.signal()
                }
                _ = wipeEnded.wait(timeout: .now() + .milliseconds(200))
            }
            return read
        }
    }

    /// PastaClaw review of #1414: a wipe that starts while a response is
    /// recorded removed, after a delete or lookup that ran for a while, runs
    /// after its save, so the save does not bring the wiped wallet's intents back.
    func testAWipeWhileARemovalIsRecordedIsNotUndoneByItsSave() async throws {
        var intent = Self.intent()
        intent.responseDocumentId = Self.documentId
        let scopeKey = UserDefaultsDashConnectStore.keyPrefix + "testnet." + Self.walletA
        let intents = WipedDuringLoad(defaults: defaults, scopeKey: scopeKey)
        intents.save([intent])
        intents.arm(wipeAfterLoad: 1)

        await PlatformDashConnectDataSource.deleteResponse(
            documentId: Self.documentId, of: intent.id, intents: intents,
            executor: AppConnectWriteExecutor(sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: { _ in }),
            now: { Self.at }, lookUp: { nil })

        XCTAssertEqual(intents.wiped.wait(timeout: .now() + .seconds(2)), .success, "the wipe ran")
        XCTAssertNil(
            defaults.object(forKey: scopeKey + UserDefaultsAppConnectIntentStore.keySuffix),
            "the wiped wallet's intents are not saved back")
    }

    /// PastaClaw review of #1414: the same for recording the document of a
    /// publish that ended on time.
    func testAWipeWhileAPublishIsRecordedIsNotUndoneByItsSave() async throws {
        let intent = Self.intent()
        let scopeKey = UserDefaultsDashConnectStore.keyPrefix + "testnet." + Self.walletA
        let intents = WipedDuringLoad(defaults: defaults, scopeKey: scopeKey)
        intents.save([intent])
        intents.arm(wipeAfterLoad: 1)

        try await PlatformDashConnectDataSource.publishAndRecord(
            intent, intents: intents, executor: AppConnectWriteExecutor(
                sleep: { try await Task.sleep(for: $0) }, log: { _ in }, submit: { _ in }),
            now: { Self.at }, platformTime: nil, createdDocumentId: { Self.documentId }, lookUp: { nil })

        XCTAssertEqual(intents.wiped.wait(timeout: .now() + .seconds(2)), .success, "the wipe ran")
        XCTAssertNil(
            defaults.object(forKey: scopeKey + UserDefaultsAppConnectIntentStore.keySuffix),
            "the wiped wallet's intents are not saved back")
    }
}

/// The approve sheet's terms and caution: expiries set and bounded at the
/// Platform time the request was resolved at, and a Refused attempt that
/// connected nothing.
@MainActor
final class ConnectionsViewModelTermsTests: XCTestCase {
    private static let phone = Date(timeIntervalSince1970: 1_791_676_800)
    private static let appId = "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F"

    private static func request(platformTimeMs: UInt64, expiresAt: UInt64) -> ConnectionRequest {
        let app = Data(repeating: 0xA1, count: 32)
        let binding = AppConnectRequest.AuthBinding(
            kind: .singleContract, securityLevel: .high, id: app,
            totalBudget: 1000, expiresAt: expiresAt, documentTypeName: nil)
        var plan = AppConnect.GrantPlan(
            appId: app, appEphemeralPubKeyHash: Data(repeating: 0x01, count: 20),
            auth: [AppConnect.AuthGrant(bindingIndex: 0, binding: binding, totalBudget: 1000, expiresAt: expiresAt)],
            encryption: [], connectionId: nil, identityHint: nil, createdAt: 0)
        plan.platformTimeMs = platformTimeMs
        var request = ConnectionRequest(loginRequest: MockDashConnectDataSource.sampleLoginRequest)
        request.login = .appConnect(plan)
        return request
    }

    func testTheLongestPresetIsInBoundsAtAPlatformTimeBehindThePhone() {
        let platform = AppConnect.milliseconds(Self.phone) - 120_000
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(store: TestDashConnectStore()), featureUnavailable: false,
            now: { Self.phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: platform, expiresAt: platform + 3_600_000)

        XCTAssertEqual(AppConnect.expiryPresetDays(within: .none).max(), 14)
        XCTAssertTrue(viewModel.setExpiry(days: 14))

        let applied = viewModel.termsAppliedPlan
        XCTAssertNotNil(applied)
        XCTAssertEqual(applied?.auth.map(\.expiresAt), [platform + 14 * 24 * 3_600_000])
        XCTAssertEqual(viewModel.expiryPresets.filter(\.isSelected).map(\.days), [14])
        XCTAssertNil(applied.flatMap { AppConnect.termsFailure(of: $0, platformTimeMs: platform) })
        XCTAssertNil(applied.flatMap { AppConnect.termsFailure(of: $0, platformTimeMs: platform + 60_000) })
    }

    func testAnExpiryPastAtPlatformTimeTurnsApproveOffWhileThePhoneClockIsBehind() {
        var phone = Self.phone
        let platform = AppConnect.milliseconds(Self.phone) + 2 * 3_600_000
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(store: TestDashConnectStore()), featureUnavailable: false,
            now: { phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: platform, expiresAt: platform + 3_600_000)
        XCTAssertNotNil(viewModel.termsAppliedPlan)

        // Two hours on: past the expiry at Platform's time, an hour before
        // it by this phone's clock.
        phone = phone.addingTimeInterval(2 * 3600)

        XCTAssertNil(viewModel.termsAppliedPlan)
        XCTAssertEqual(
            viewModel.approveDisabledReason,
            String(
                localized: "This expiry has passed. Pick another one, then approve.",
                comment: "DashConnect approve sheet: the chosen expiry is in the past"))
    }

    func testARefusedAttemptKeepsTheFirstConnectionCaution() async {
        let refused = DAppConnection(
            id: Self.appId, name: "Yappr", url: "yap.pr", status: .refused, updatedAt: Self.phone)
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(initial: [refused], store: TestDashConnectStore()),
            featureUnavailable: false, now: { Self.phone })
        let deadline = Date().addingTimeInterval(2)
        while !viewModel.hasReadRows, Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(viewModel.hasReadRows)

        viewModel.pendingRequest = ConnectionRequest(loginRequest: MockDashConnectDataSource.sampleLoginRequest)

        XCTAssertEqual(viewModel.pendingRequest?.appContractId, Self.appId)
        XCTAssertTrue(viewModel.pendingIsFirstConnection)
    }

    // MARK: Username

    func testALoginIsNotTakenWhileTheUsernameStaysUnread() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, now: { Self.phone },
            usernameReadTimeout: .milliseconds(50))

        viewModel.onQRScanned("login")
        XCTAssertTrue(viewModel.isWaitingForUsername)
        XCTAssertNil(viewModel.message, "nothing is refused while the names may still load")

        await waitUntil { viewModel.message != nil }
        XCTAssertEqual(spy.resolvedCount, 0)
        XCTAssertNil(viewModel.pendingRequest)
        XCTAssertFalse(viewModel.isWaitingForUsername)
        XCTAssertFalse(viewModel.needsUsername, "the user is not asked to create a name they may have")
        XCTAssertEqual(viewModel.message?.text, ConnectionsViewModel.usernameUnreadText)
    }

    func testALinkThatColdStartsTheWalletIsTakenOnceTheNamesAreRead() async {
        for signal in [
            Notification.Name.DWDashPayRegistrationStatusUpdated, SwiftDashSDKHost.runtimeDidStartNotification,
            DWSameSeedIdentityRecoveryCoordinator.didSettleNotification,
        ] {
            var username = ConnectionsViewModel.UsernameState.unknown
            let center = NotificationCenter()
            let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
            let viewModel = ConnectionsViewModel(
                dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone },
                notificationCenter: center)

            viewModel.onURIReceived("login")
            XCTAssertEqual(spy.resolvedCount, 0, "\(signal)")
            XCTAssertTrue(viewModel.isWaitingForUsername, "\(signal)")

            username = .present
            center.post(name: signal, object: nil)
            await waitUntil { viewModel.pendingRequest != nil }

            XCTAssertNotNil(viewModel.pendingRequest, "\(signal)")
            XCTAssertFalse(viewModel.isWaitingForUsername, "\(signal)")
            XCTAssertNil(viewModel.message, "\(signal)")
        }
    }

    func testAHeldLinkIsRefusedOnceTheNamesShowNoUsername() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone },
            notificationCenter: center)
        viewModel.onURIReceived("login")

        username = .missing
        center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { viewModel.needsUsername }

        XCTAssertEqual(spy.resolvedCount, 0)
        XCTAssertNil(viewModel.pendingRequest)
        XCTAssertFalse(viewModel.isWaitingForUsername)
    }

    func testAHeldLinkStartsTheNamesReadAgain() async {
        var rereads = 0
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, rereadUsername: { rereads += 1; return true },
            now: { Self.phone })

        viewModel.onURIReceived("first")
        await waitUntil { rereads == 1 }
        XCTAssertEqual(rereads, 1, "a read that failed before is not left to retry by itself")
        viewModel.onURIReceived("second")
        await waitUntil { rereads == 2 }
        XCTAssertEqual(rereads, 2, "every held request has a read on its way")
    }

    /// A retry of the identity's recovery is capped, so only a request that
    /// reads as one for this network may spend it: one that does not is
    /// refused at once, with no read started.
    func testAHeldLinkThatDoesNotReadSpendsNoRetry() async {
        var rereads = 0
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.parseFailure = DashConnectPlatformError.unsupportedRequestNetwork(expected: .testnet, actual: .mainnet)
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, rereadUsername: { rereads += 1; return true },
            now: { Self.phone })

        viewModel.onURIReceived("dashpay://connect?malformed")
        await waitUntil { viewModel.message != nil }

        XCTAssertEqual(rereads, 0)
        XCTAssertFalse(viewModel.isWaitingForUsername)
        XCTAssertEqual(spy.resolvedCount, 0)
        XCTAssertNotEqual(viewModel.message?.text, ConnectionsViewModel.usernameUnreadText, "it is refused for what it is")

        spy.parseFailure = nil
        viewModel.onURIReceived("login")
        await waitUntil { rereads == 1 }
        XCTAssertEqual(rereads, 1, "a request that reads still starts the read")
        XCTAssertTrue(viewModel.isWaitingForUsername)
    }

    /// A held login whose read could not start (a recovery run was already
    /// going) asks for one when a run ends without the names, and asks only
    /// once per hold: the recovery runs it may ask for are capped, so a link
    /// waiting through an outage leaves the rest to the next link the user
    /// sends. A run that ends with the names lets it go on.
    func testAHeldLinkAsksOnceWhenARecoveryRunEndsWithoutTheNames() async {
        var asks = 0
        var aReadCanStart = false
        var username = ConnectionsViewModel.UsernameState.unknown
        var namesChecks = 0
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { namesChecks += 1; return username },
            rereadUsername: { asks += 1; return aReadCanStart },
            now: { Self.phone }, notificationCenter: center)

        viewModel.onURIReceived("login")
        await waitUntil { asks == 1 }

        aReadCanStart = true
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        await waitUntil { asks == 2 }
        XCTAssertEqual(asks, 2, "the run going when it came ended without the names: it asks now")

        // Each signal checks the names first: both are handled once the
        // checks are counted, while the names are still unread.
        let checksBefore = namesChecks
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await waitUntil { namesChecks >= checksBefore + 2 }
        XCTAssertGreaterThanOrEqual(namesChecks, checksBefore + 2)
        XCTAssertEqual(asks, 2, "the run it asked for ended without the names: it does not ask again")
        XCTAssertTrue(viewModel.isWaitingForUsername)

        username = .present
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertEqual(asks, 2, "names read: nothing more is asked")
        XCTAssertFalse(viewModel.isWaitingForUsername)
    }

    /// A newer link is a new hold: it may ask for a read of its own.
    func testEachHeldLinkAsksForItsOwnRead() async {
        var asks = 0
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown },
            rereadUsername: { asks += 1; return true }, now: { Self.phone }, notificationCenter: center)

        viewModel.onURIReceived("first")
        await waitUntil { asks == 1 }
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        viewModel.onURIReceived("second")
        await waitUntil { asks == 2 }
        await Task.yield()
        XCTAssertEqual(asks, 2)
    }

    /// A held login whose read could not start because a names read was
    /// already going asks again when that read ends without the names, on
    /// either identity signal; a read that ends with them lets it go on
    /// without asking.
    func testAHeldLinkAsksAgainWhenAReadGoingWhenItCameFails() async {
        for signal in [Notification.Name.DWDashPayRegistrationStatusUpdated, SwiftDashSDKHost.runtimeDidStartNotification] {
            var asks = 0
            var aReadCanStart = false
            var username = ConnectionsViewModel.UsernameState.unknown
            let center = NotificationCenter()
            let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
            let viewModel = ConnectionsViewModel(
                dataSource: spy, featureUnavailable: false, usernameState: { username },
                rereadUsername: { asks += 1; return aReadCanStart },
                now: { Self.phone }, notificationCenter: center)

            viewModel.onURIReceived("login")
            await waitUntil { asks == 1 }

            aReadCanStart = true
            center.post(name: signal, object: nil)
            await waitUntil { asks == 2 }
            XCTAssertEqual(asks, 2, "the read going when it came failed: it asks now, \(signal.rawValue)")

            username = .present
            center.post(name: signal, object: nil)
            await waitUntil { viewModel.pendingRequest != nil }
            XCTAssertEqual(asks, 2, "names read: nothing more is asked, \(signal.rawValue)")
        }
    }

    /// A read the held login asked for that was dropped before it ran (a
    /// stop, a wipe or a switch refused the queued retry, or a newer read
    /// replaced it) gives the hold its ask back: it asks again, at once or
    /// at the next signal, and still once per read that starts.
    func testAHeldLinkAsksAgainWhenItsReadWasDropped() async {
        var asks = 0
        var aReadCanStart = true
        var namesChecks = 0
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { namesChecks += 1; return .unknown },
            rereadUsername: { asks += 1; return aReadCanStart },
            now: { Self.phone }, notificationCenter: center)

        viewModel.onURIReceived("login")
        await waitUntil { asks == 1 }

        aReadCanStart = false
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.askedReadDroppedNotification, object: nil)
        await waitUntil { asks == 2 }
        XCTAssertEqual(asks, 2, "its read was dropped: it asks, and none can start during the stop")

        aReadCanStart = true
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        await waitUntil { asks == 3 }
        let checksBefore = namesChecks
        center.post(name: DWSameSeedIdentityRecoveryCoordinator.didSettleNotification, object: nil)
        await waitUntil { namesChecks > checksBefore }
        XCTAssertEqual(asks, 3, "the read that started is its one ask")
        XCTAssertTrue(viewModel.isWaitingForUsername)
    }

    /// A recovery run that ends while the held request's parse is still
    /// going asks for nothing: a request that may not read must not spend a
    /// capped recovery run. The parse that succeeds asks once.
    func testARecoveryRunEndingBeforeTheParseAsksForNothing() async {
        var asks = 0
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown },
            rereadUsername: { asks += 1; return false }, now: { Self.phone })

        viewModel.onURIReceived("login")
        // Before the parse's task runs.
        viewModel.identityRecoveryEnded()
        XCTAssertEqual(asks, 0, "the request is not known to read yet")

        await waitUntil { asks == 1 }
        XCTAssertEqual(asks, 1, "it reads: it asks")

        spy.parseFailure = DashConnectPlatformError.unsupportedRequestNetwork(expected: .testnet, actual: .mainnet)
        viewModel.onURIReceived("dashpay://connect?malformed")
        viewModel.identityRecoveryEnded()
        await waitUntil { viewModel.message != nil }
        XCTAssertEqual(asks, 1, "one that does not read asks for nothing, before or after its parse")
    }

    /// A held request whose wallet changed while its parse ran is dropped
    /// without a word: neither its parse error nor a recovery retry belongs
    /// to the wallet now open.
    func testAHeldLinkWhoseWalletChangedDuringItsParseIsDroppedQuietly() async {
        for failsToParse in [false, true] {
            var rereads = 0
            var wallet = Self.scope("testnet", "a")
            let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
            if failsToParse {
                spy.parseFailure = DashConnectPlatformError.unsupportedRequestNetwork(expected: .testnet, actual: .mainnet)
            }
            let viewModel = ConnectionsViewModel(
                dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, rereadUsername: { rereads += 1; return true },
                walletScope: { wallet }, now: { Self.phone })

            viewModel.onURIReceived("login")
            // Before the parse's task runs.
            wallet = Self.scope("testnet", "b")
            await waitUntil { spy.parseCount == 1 && !viewModel.isWaitingForUsername }

            XCTAssertFalse(viewModel.isWaitingForUsername, "failsToParse: \(failsToParse)")
            XCTAssertEqual(rereads, 0, "no retry of the other wallet's recovery, failsToParse: \(failsToParse)")
            XCTAssertNil(viewModel.message, "no answer under the other wallet, failsToParse: \(failsToParse)")
        }
    }

    func testANewerLinkReplacesTheHeldOne() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let sample = MockDashConnectDataSource.sampleLoginRequest
        func login(_ label: String) -> DashKeyRequest {
            DashKeyRequest(appEphemeralPubKey: sample.appEphemeralPubKey, contractId: sample.contractId,
                           label: label, network: sample.network, appConnect: sample.appConnect)
        }
        spy.loginsByContent = ["first": login("first"), "second": login("second")]
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone },
            notificationCenter: center)
        viewModel.onURIReceived("first")
        viewModel.onURIReceived("second")
        await waitUntil { spy.parseCount == 2 }

        username = .present
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await waitUntil { viewModel.pendingRequest != nil }

        XCTAssertEqual(spy.resolvedLogins.map(\.label), ["second"], "only the newer hold reaches the sheet")
    }

    /// A `dash-key:` or `dash-st:` code is a newer request too: it is
    /// refused at once, and the held link is dropped without an answer.
    func testALegacyCodeReplacesTheHeldLinkAndIsRefused() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone },
            notificationCenter: center)
        viewModel.onURIReceived("first")
        XCTAssertTrue(viewModel.isWaitingForUsername)

        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        XCTAssertFalse(viewModel.isWaitingForUsername)
        XCTAssertEqual(viewModel.message?.text, AppConnect.legacyCodeRefusal.localizedDescription)

        username = .present
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(viewModel.pendingRequest)
        XCTAssertEqual(spy.resolvedCount, 0)
    }

    /// A refused code does not need the username: it reads no names, on a
    /// link or a scan, whatever case its scheme is in.
    func testALegacyCodeReadsNoUsername() {
        var reads = 0
        let viewModel = ConnectionsViewModel(
            dataSource: LoginApprovalSpy(shown: []), featureUnavailable: false,
            usernameState: { reads += 1; return .unknown }, now: { Self.phone })
        let readsAtOpen = reads

        viewModel.onURIReceived("dash-key:abc?n=t&v=2")
        viewModel.onQRScanned("DASH-ST:abc")

        XCTAssertEqual(reads, readsAtOpen, "no name read for a refused code")
        XCTAssertEqual(viewModel.message?.text, AppConnect.legacyCodeRefusal.localizedDescription)
    }

    /// The route's log line names the kind of code, never text the code carries.
    func testTheRouteLogsOnlyAFixedLabel() {
        let label = DashConnectHostingController.logLabel
        XCTAssertEqual(label("dashpay://connect?p=abc"), "dashpay://connect")
        XCTAssertEqual(label("DASHPAY://Connect?p=abc"), "dashpay://connect")
        XCTAssertEqual(label("dash-key:abc?n=t&v=2"), "dash-key/dash-st")
        XCTAssertEqual(label("dash-st:abc"), "dash-key/dash-st")
        // A combining mark after the scheme: the code is still classified, and
        // no text before a later colon reaches the label.
        XCTAssertEqual(label("dash-key:\u{0301}secret:rest"), "dash-key/dash-st")
        XCTAssertEqual(label("secret-text:more"), "other")
        XCTAssertEqual(label("no colon at all"), "other")
    }

    func testAnIdentityNotKnownYetIsUnknownNotMissing() {
        typealias Host = DashConnectHostingController
        func state(loading: Bool = false, recovering: Bool = false, identity: Bool, loaded: Bool, names: Bool)
            -> ConnectionsViewModel.UsernameState {
            Host.usernameState(
                isLoading: loading, recoveryPending: recovering, hasIdentity: identity, namesAreLoaded: loaded,
                hasUsernames: names)
        }
        XCTAssertEqual(state(loading: true, identity: false, loaded: false, names: false), .unknown,
                       "the SDK has not started: the identity is not known to be absent")
        XCTAssertEqual(state(recovering: true, identity: false, loaded: false, names: false), .unknown,
                       "a restored wallet's identity row comes with recovery")
        XCTAssertEqual(state(loading: true, identity: true, loaded: false, names: false), .unknown)
        XCTAssertEqual(state(identity: false, loaded: false, names: false), .missing)
        XCTAssertEqual(state(recovering: true, identity: true, loaded: true, names: true), .present,
                       "an identity row in hand does not wait for recovery")
        XCTAssertEqual(state(identity: true, loaded: true, names: false), .missing)
        XCTAssertEqual(state(identity: true, loaded: true, names: true), .present)
    }

    func testAHeldLinkIsNotTakenUnderAnotherWallet() async {
        for (from, to) in [(Self.scope("testnet", "a"), Self.scope("testnet", "b")),
                           (Self.scope("testnet", "a"), Self.scope("mainnet", "a")),
                           (Self.scope("testnet", nil), Self.scope("mainnet", "a")),
                           (Self.scope("devnet-a", "x"), Self.scope("devnet-b", "x")),
                           (Self.scope("devnet-a", nil), Self.scope("devnet-b", "x"))] {
            var username = ConnectionsViewModel.UsernameState.unknown
            var wallet = from
            let center = NotificationCenter()
            let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
            let viewModel = ConnectionsViewModel(
                dataSource: spy, featureUnavailable: false, usernameState: { username }, walletScope: { wallet },
                now: { Self.phone }, notificationCenter: center)
            viewModel.onURIReceived("login")

            wallet = to
            username = .present
            center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
            await waitUntil { !viewModel.isWaitingForUsername }

            XCTAssertEqual(spy.resolvedCount, 0, "a request is answered only under the wallet it came to: \(from) → \(to)")
            XCTAssertNil(viewModel.pendingRequest)
        }
    }

    /// A wallet switch drops the held login at the next signal, even while
    /// the new wallet's names are still unread: its overlay does not stay up
    /// over the other wallet's page until the timeout.
    func testAHeldLinkGoesAtTheNextSignalAfterASwitchWhileNamesAreUnread() async {
        var wallet = Self.scope("testnet", "a")
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, walletScope: { wallet },
            now: { Self.phone }, notificationCenter: center)
        viewModel.onURIReceived("login")
        XCTAssertTrue(viewModel.isWaitingForUsername)

        wallet = Self.scope("testnet", "b")
        center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { !viewModel.isWaitingForUsername }

        XCTAssertFalse(viewModel.isWaitingForUsername)
        XCTAssertNil(viewModel.message, "nothing is answered under the other wallet")
        XCTAssertEqual(spy.resolvedCount, 0)
    }

    func testALinkHeldBeforeTheWalletOpensGoesOnUnderTheWalletThatOpens() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        var wallet = Self.scope("testnet", nil)
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, walletScope: { wallet },
            now: { Self.phone }, notificationCenter: center)
        viewModel.onURIReceived("login")
        XCTAssertTrue(viewModel.isWaitingForUsername)

        wallet = Self.scope("testnet", "a")
        username = .present
        center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { viewModel.pendingRequest != nil }

        XCTAssertEqual(spy.resolvedCount, 1, "the kept wallet opening after a first-launch link is the wallet it came to")
    }

    func testALinkHeldBeforeTheWalletOpensIsDroppedWhenThatWalletIsSwitchedAway() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        var wallet = Self.scope("testnet", nil)
        let center = NotificationCenter()
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        var reads = 0
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { reads += 1; return username },
            walletScope: { wallet }, now: { Self.phone }, notificationCenter: center)
        viewModel.onURIReceived("login")

        wallet = Self.scope("testnet", "a")
        let readsBeforeTheWalletOpened = reads
        center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { reads > readsBeforeTheWalletOpened }
        XCTAssertTrue(viewModel.isWaitingForUsername)
        wallet = Self.scope("testnet", "b")
        username = .present
        center.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { !viewModel.isWaitingForUsername }

        XCTAssertEqual(spy.resolvedCount, 0, "once a wallet opened, a switch to another drops the held request")
        XCTAssertNil(viewModel.pendingRequest)
    }

    private static func scope(_ network: String, _ walletId: String?) -> ConnectionsViewModel.WalletScope {
        ConnectionsViewModel.WalletScope(network: network, walletId: walletId)
    }

    func testALoginIsNotApprovedWhileTheUsernameIsUnread() async {
        var username = ConnectionsViewModel.UsernameState.present
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }

        username = .unknown
        viewModel.approvePendingRequest()

        XCTAssertEqual(spy.approvedConsents, [])
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.usernameUnreadText)
    }

    /// The page's alert cannot show over the approve sheet: a request that
    /// comes while the sheet is up is refused on the sheet, even when the
    /// username was lost or became unread meanwhile (#1517).
    func testARequestOverTheSheetIsRefusedOnItWhateverTheUsername() async {
        for lost in [ConnectionsViewModel.UsernameState.missing, .unknown] {
            var username = ConnectionsViewModel.UsernameState.present
            let shown = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
            let spy = LoginApprovalSpy(shown: [shown])
            let viewModel = ConnectionsViewModel(
                dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone })
            viewModel.onQRScanned("login")
            await waitUntil { viewModel.pendingRequest != nil }

            username = lost
            viewModel.onURIReceived("second")

            XCTAssertEqual(viewModel.pendingRequest, shown, "\(lost)")
            XCTAssertEqual(viewModel.anotherRequestNote?.contains("Another DashConnect request arrived"), true, "\(lost)")
            XCTAssertNil(viewModel.message, "\(lost): nothing goes to the page under the sheet")
            // A terms sheet over the approval says it too.
            XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText, "\(lost)")
        }
    }

    /// Only the refusal of another request is repeated on a terms sheet: the
    /// approval's other notes are about the request under it.
    func testATermsSheetRepeatsOnlyTheRefusalOfAnotherRequest() async {
        var username = ConnectionsViewModel.UsernameState.present
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertNil(viewModel.anotherRequestNote)

        username = .unknown
        viewModel.approvePendingRequest()
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.usernameUnreadText)
        XCTAssertNil(viewModel.anotherRequestNote)
    }

    func testTheRefusalOfAnotherRequestCanBeClosedAndNothingElse() async {
        var username = ConnectionsViewModel.UsernameState.present
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { username }, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        let shown = viewModel.pendingRequest
        viewModel.onQRScanned("second")
        await waitUntil { viewModel.anotherRequestNote != nil }

        viewModel.dismissAnotherRequestNote()
        XCTAssertNil(viewModel.approveError)
        XCTAssertNil(viewModel.anotherRequestNote)
        XCTAssertEqual(viewModel.pendingRequest, shown, "closing the note keeps the request on the sheet")

        // Any other note on the sheet stays: it explains why Approve did not go.
        username = .unknown
        viewModel.approvePendingRequest()
        viewModel.dismissAnotherRequestNote()
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.usernameUnreadText)
    }

    /// Closing the refusal of another request shows the approval's own note
    /// again: here, the balance refusal that tells the user to top up.
    func testASheetWithoutACloseShowsBothNotes() {
        let other = ConnectionsViewModel.anotherRequestArrivedText
        let own = ConnectionsViewModel.topUpThenAskAgainText
        XCTAssertEqual(ConnectionsViewModel.sheetNote(anotherRequest: other, own: own), other + "\n" + own)
        XCTAssertEqual(ConnectionsViewModel.sheetNote(anotherRequest: nil, own: own), own)
        XCTAssertEqual(ConnectionsViewModel.sheetNote(anotherRequest: other, own: nil), other)
        XCTAssertNil(ConnectionsViewModel.sheetNote(anotherRequest: nil, own: nil))
    }

    func testClosingTheRefusalOfAnotherRequestShowsTheApprovalsOwnNoteAgain() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approveError = ConnectionsViewModel.topUpThenAskAgainText

        viewModel.onURIReceived("second")
        XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText)
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.topUpThenAskAgainText, "not replaced")

        viewModel.dismissAnotherRequestNote()
        XCTAssertNil(viewModel.anotherRequestNote)
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.topUpThenAskAgainText, "shown again")

        // Gone with the approval.
        viewModel.onURIReceived("third")
        viewModel.pendingRequest = nil
        XCTAssertNil(viewModel.anotherRequestNote)
    }

    func testTheUsernameIsReadAgainOnceTheNamesLoad() async {
        var username = ConnectionsViewModel.UsernameState.unknown
        let center = NotificationCenter()
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(store: TestDashConnectStore()), featureUnavailable: false,
            usernameState: { username }, now: { Self.phone }, notificationCenter: center)
        XCTAssertTrue(viewModel.usernameUnknown)
        XCTAssertFalse(viewModel.needsUsername)

        username = .missing
        center.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        await waitUntil { viewModel.needsUsername }

        XCTAssertTrue(viewModel.needsUsername)
        XCTAssertFalse(viewModel.usernameUnknown)
    }

    func testARefusedAttemptAloneIsNothingConnected() async {
        let refused = DAppConnection(
            id: Self.appId, name: "Yappr", url: "yap.pr", status: .refused, updatedAt: Self.phone)
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(initial: [refused], store: TestDashConnectStore()),
            featureUnavailable: false, usernameState: { .missing }, now: { Self.phone })
        await waitUntil { viewModel.hasReadRows }

        XCTAssertTrue(viewModel.hasConnectionsOrHistory, "the row is still listed, with its Remove action")
        XCTAssertFalse(viewModel.hasConnectedOrHistory, "the page still offers to create a username")
    }

    // MARK: Expiry refused at Platform's time

    func testAnExpiryPlatformRefusedTurnsApproveOff() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.approveFailures = [DashConnectPlatformError.approvalTermsExpired]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertNotNil(viewModel.termsAppliedPlan)
        // A second link left its refusal open on the sheet.
        viewModel.onURIReceived("second")
        XCTAssertNotNil(viewModel.anotherRequestNote)

        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }
        XCTAssertNil(viewModel.anotherRequestNote, "what Approve did shows, not the other request's refusal")

        // The phone's clock has not moved, but Platform's time is past the
        // expiry: the same terms are not offered again.
        XCTAssertNil(viewModel.termsAppliedPlan)
        XCTAssertEqual(
            viewModel.approveDisabledReason,
            String(
                localized: "This expiry has passed. Pick another one, then approve.",
                comment: "DashConnect approve sheet: the chosen expiry is in the past"))
        XCTAssertNotNil(viewModel.pendingRequest)
    }

    /// A link that comes while Approve is out is refused onto the sheet;
    /// what Approve then did shows, not that refusal (here: Platform
    /// refused the expiry, and the sheet says to pick another one).
    func testWhatApproveDidSupersedesARefusalThatCameWhileItWasOut() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.approveFailures = [DashConnectPlatformError.approvalTermsExpired]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        spy.suspendsApproval = true

        viewModel.approvePendingRequest()
        await waitUntil { spy.isApprovalSuspended }
        viewModel.onURIReceived("second")
        XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText)

        spy.releaseApproval()
        await waitUntil { !viewModel.isApproving }
        XCTAssertNil(viewModel.anotherRequestNote)
        XCTAssertNil(viewModel.termsAppliedPlan)
        XCTAssertNotNil(viewModel.approveDisabledReason)
    }

    /// The same for "Try again" on a sheet that could not tell which login
    /// it would run: the rebuilt sheet shows, not the refusal.
    func testWhatTryAgainDidSupersedesARefusalThatCameWhileItWasOut() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        spy.holdsRebuild = true

        viewModel.retryPendingRequest()
        await waitUntil { spy.isRebuildSuspended }
        viewModel.onURIReceived("second")
        XCTAssertEqual(viewModel.anotherRequestNote, ConnectionsViewModel.anotherRequestArrivedText)

        spy.releaseRebuild()
        await waitUntil { !viewModel.isApproving }
        XCTAssertNil(viewModel.anotherRequestNote)
        XCTAssertNotNil(viewModel.pendingRequest)
    }

    /// Picking a funding limit is acting on the request on screen: the
    /// refusal of another request goes, and the sheet's own state shows.
    func testAFundingLimitSetSupersedesTheRefusalOfAnotherRequest() async throws {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.onURIReceived("second")
        XCTAssertNotNil(viewModel.anotherRequestNote)

        let preset = try XCTUnwrap(viewModel.fundingPresets.last?.credits)
        XCTAssertTrue(viewModel.setFundingLimit(preset))
        XCTAssertNil(viewModel.anotherRequestNote)
    }

    /// The same for an expiry: after Platform refused the old one, the
    /// refusal of another request does not stay over the new choice.
    func testAnExpirySetSupersedesTheRefusalOfAnotherRequest() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.onURIReceived("second")
        XCTAssertNotNil(viewModel.anotherRequestNote)

        XCTAssertTrue(viewModel.setExpiry(days: 7))
        XCTAssertNil(viewModel.anotherRequestNote)
    }

    /// The approval and its terms sheets hide their header close while the
    /// refusal of another request shows its own: two buttons VoiceOver reads
    /// as "Close", one of them declining the request.
    func testTheSheetsHeaderCloseIsHiddenWhileTheRefusalShowsItsOwn() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }
        XCTAssertTrue(viewModel.showsSheetCloseButton)

        viewModel.onURIReceived("second")
        XCTAssertFalse(viewModel.showsSheetCloseButton)

        viewModel.dismissAnotherRequestNote()
        XCTAssertTrue(viewModel.showsSheetCloseButton)
    }

    // MARK: Balance

    func testABalanceRefusalOffersATopUpAndNoSecondApproval() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.approveFailures = [DashConnectPlatformError.networkRefused(code: PlatformConsensusCode.identityInsufficientBalance)]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }

        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }

        XCTAssertTrue(viewModel.approveNeedsTopUp)
        XCTAssertEqual(viewModel.approveError, ConnectionsViewModel.topUpThenAskAgainText)
        // The attempt was recorded before it was sent: this request counts
        // as answered, so the app is asked for a new one.
        viewModel.approvePendingRequest()
        XCTAssertEqual(spy.approvedConsents.count, 1)
    }

    func testANetworkRefusalOtherThanBalanceIsTheRequestsAnswer() async {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.approveFailures = [DashConnectPlatformError.networkRefused(code: 40100)]
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.onQRScanned("login")
        await waitUntil { viewModel.pendingRequest != nil }

        viewModel.approvePendingRequest()
        await waitUntil { spy.approvedConsents.count == 1 && !viewModel.isApproving }

        XCTAssertEqual(viewModel.pendingRequest?.login.isApprovable, false)
        XCTAssertEqual(
            viewModel.pendingRequest?.login,
            .refused(AppConnect.Refusal(.failed, DashConnectPlatformError.networkRefused(code: 40100).localizedDescription)))
        XCTAssertFalse(viewModel.approveNeedsTopUp)
        XCTAssertNil(viewModel.approveError)
        viewModel.approvePendingRequest()
        XCTAssertEqual(spy.approvedConsents.count, 1)
    }

    // MARK: Expiry presets

    func testAPresetAlreadyPastIsNotTaken() {
        var phone = Self.phone
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(store: TestDashConnectStore()), featureUnavailable: false,
            now: { phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
        let before = viewModel.approvalTerms?.expiresAt

        phone = phone.addingTimeInterval(8 * 24 * 3600)

        XCTAssertFalse(viewModel.setExpiry(days: 7))
        XCTAssertEqual(viewModel.approvalTerms?.expiresAt, before)
        XCTAssertTrue(viewModel.setExpiry(days: 14))
    }

    func testThePickerRangeHoldsWhenThePhoneClockRunsPastTheLatestExpiry() {
        var phone = Self.phone
        let viewModel = ConnectionsViewModel(
            dataSource: MockDashConnectDataSource(store: TestDashConnectStore()), featureUnavailable: false,
            now: { phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
        let before = viewModel.approvalTerms?.expiresAt

        phone = phone.addingTimeInterval(AppConnect.lifetimeWithoutNetworkBound + 24 * 3600)

        let range = viewModel.expiryDateRange
        XCTAssertEqual(range.lowerBound, range.upperBound)
        XCTAssertEqual(range.upperBound, viewModel.latestExpiry)
        XCTAssertFalse(viewModel.setExpiry(date: range.upperBound))
        XCTAssertEqual(viewModel.approvalTerms?.expiresAt, before)
    }

    // MARK: Return step

    func testALinkThatDoesNotReadKeepsTheReturnStep() async throws {
        var request = MockDashConnectDataSource.sampleLoginRequest
        request.appConnect = try DashConnectUri.parseConnectRequest("dashpay://connect?v=2&n=d&r=AgPoPLkn6F-WrlCpXKO-Icx6N1UTmpQbFdmbAa9P7PDScPiDPHotWKuBbCSukV_iqpRnZYi0Z7oenyskwaPff9t4BVlhcHByAjICAbBZDlkmnGiFrPcdJ9386FGH4syXNsQulYEnzTW-bTjoAAAAC6Q7dAAAAAGi9760AAI6AQKiobSsb-8i6ioaaOgSNkSzV4dfa0EsGBCSgcFG57JxvAAAAAA7msoAAAABove-tAAHcHJvZmlsZQMQppsbT2ZmgUU97Dc0ZnpasgQh-IM8ei1Yq4FsJK6RX-KqlGdliLRnuh6fKyTBo99_23gBBggAAAGhKEJcAA&cb=https%3A%2F%2Fyap.pr%2Fconnect%3Fr%3Dd77dc0da9df83a47755a15c42c5d9db9d7a7fd62")
        let shown = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
        let spy = LoginApprovalSpy(shown: [shown], loginRequest: request)
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, openURL: { _ in }, now: { Self.phone })
        viewModel.onURIReceived("login")
        await waitUntil { viewModel.pendingRequest != nil }
        viewModel.approvePendingRequest()
        await waitUntil { viewModel.pendingRequest == nil }
        let asked = try XCTUnwrap(viewModel.pendingReturn)

        spy.parseFailure = DashConnectPlatformError.noIdentity
        viewModel.onURIReceived("not a request")
        await waitUntil { viewModel.returnStepNote != nil }
        XCTAssertEqual(spy.parseCount, 2)

        XCTAssertEqual(viewModel.pendingReturn, asked)
        // The page's alert cannot show over the return step: the failure is said on it.
        XCTAssertEqual(viewModel.returnStepNote?.contains("Could not complete the DashConnect request"), true)
        XCTAssertNil(viewModel.message)
    }

    // MARK: Fast link resolution & deferred refresh

    func testResolvingRequestPublishesBusyStateAndDefersRefreshUntilSheetDismisses() async {
        let spy = ResolvingRequestSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })

        viewModel.onURIReceived("dashpay://connect?v=2")
        await waitUntil { spy.isResolutionSuspended }

        XCTAssertTrue(viewModel.isResolvingRequest)

        await viewModel.refreshConnections()
        XCTAssertEqual(spy.refreshCount, 0, "refreshConnections must defer while a connect request is resolving")

        spy.releaseResolution()
        await waitUntil { viewModel.pendingRequest != nil && !viewModel.isResolvingRequest }

        XCTAssertFalse(viewModel.isResolvingRequest)
        XCTAssertEqual(spy.refreshCount, 0, "deferred refresh waits until the approve sheet dismisses")

        viewModel.denyPendingRequest(asksToReturn: false)
        viewModel.approveSheetDismissed()
        await waitUntil { spy.refreshCount == 1 }
        XCTAssertEqual(spy.refreshCount, 1)
    }

    func testDeferredRefreshRunsImmediatelyWhenParseFailsWithoutPresentingSheet() async {
        let spy = ResolvingRequestSpy()
        spy.parseFailure = DashConnectMockError.notDashConnectQrCode
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })

        viewModel.onURIReceived("not-a-connect-link")
        await waitUntil { spy.isParseSuspended }

        await viewModel.refreshConnections()
        XCTAssertEqual(spy.refreshCount, 0)

        spy.releaseParse()
        await waitUntil { viewModel.message != nil && !viewModel.isResolvingRequest }
        await waitUntil { spy.refreshCount == 1 }
        XCTAssertEqual(spy.refreshCount, 1)
    }

    func testOwnerMemoryRemembersContractOwnersPerNetworkScopeAndSeparatesGroups() async {
        let memory = PlatformDashConnectDataSource.OwnerMemory()
        let appId = Data(repeating: 0xAA, count: 32)
        let ownerA = Data(repeating: 0x11, count: 32)
        let ownerB = Data(repeating: 0x22, count: 32)

        XCTAssertNil(memory.cachedContractOwner(for: appId, network: "testnet "))
        memory.rememberContractOwner(ownerA, for: appId, network: "testnet ")
        memory.rememberContractOwner(ownerB, for: appId, network: "mainnet ")

        XCTAssertEqual(memory.cachedContractOwner(for: appId, network: "testnet "), ownerA)
        XCTAssertEqual(memory.cachedContractOwner(for: appId, network: "mainnet "), ownerB)
        XCTAssertNil(memory.cachedContractOwner(for: appId, network: "devnet "))

        // A cached group attribution entry under the same ID must not leak into contract lookups.
        let groupId = Data(repeating: 0xBB, count: 32)
        _ = await memory.owners(
            contracts: [], groups: [groupId], network: "testnet ",
            readContract: { _ in [:] },
            readGroup: { _ in ["ownerId": ownerA.toBase58String(), "adminIds": [ownerB.toBase58String()]] })
        XCTAssertNil(memory.cachedContractOwner(for: groupId, network: "testnet "))
    }

    func testRefreshConnectionsDefersWhenPendingRequestIsAlreadyPresented() async {
        let spy = ResolvingRequestSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)

        await viewModel.refreshConnections()
        XCTAssertEqual(spy.refreshCount, 0, "refreshConnections must defer while an approve sheet is on screen")

        viewModel.denyPendingRequest(asksToReturn: false)
        viewModel.approveSheetDismissed()
        await waitUntil { spy.refreshCount == 1 }
        XCTAssertEqual(spy.refreshCount, 1)
    }

    func testDeferredRefreshSurvivesFailingDisconnectAndRunsOnceIdle() async {
        let connection = MockDashConnectDataSource.sample(.active)
        let spy = ResolvingRequestSpy(listingSubject: CurrentValueSubject(
            DashConnectListing(scope: "test", rows: [connection], disconnected: [])))
        spy.disconnectFailure = DashConnectMockError.notDashConnectQrCode
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })
        viewModel.pendingRequest = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)

        await viewModel.refreshConnections()
        XCTAssertEqual(spy.refreshCount, 0)

        // Dismiss the sheet (schedules deferred refresh Task), then start a disconnect
        // synchronously before that Task runs so refreshConnections() hits its busy guard.
        viewModel.denyPendingRequest(asksToReturn: false)
        viewModel.approveSheetDismissed()
        viewModel.disconnect(connection)
        XCTAssertTrue(viewModel.isDisconnecting)

        await waitUntil { spy.isDisconnectSuspended }
        XCTAssertEqual(spy.refreshCount, 0, "refresh must wait while disconnect is running")

        spy.releaseDisconnect()
        await waitUntil { !viewModel.isDisconnecting && spy.refreshCount == 1 }
        XCTAssertFalse(viewModel.isDisconnecting)
        XCTAssertEqual(spy.refreshCount, 1, "deferred refresh must survive early disconnect failure")
    }

    func testNoUsernameRequestArrivingBeforeRowsLoadFollowsADR0058OnceRowsDeliver() async {
        let emptySubject = CurrentValueSubject<DashConnectListing, Never>(
            DashConnectListing(scope: "test", rows: [], disconnected: []))
        let emptyViewModel = ConnectionsViewModel(
            dataSource: ResolvingRequestSpy(listingSubject: emptySubject),
            featureUnavailable: false,
            usernameState: { .missing },
            now: { Self.phone })
        XCTAssertFalse(emptyViewModel.hasReadRows)
        emptyViewModel.onURIReceived("dashpay://connect?v=2")
        XCTAssertNil(emptyViewModel.message, "must wait for rows before deciding whether to show an alert")

        await waitUntil { emptyViewModel.hasReadRows }
        XCTAssertNil(emptyViewModel.message, "create-username page must stay silent without an alert (ADR-0058)")

        let connectedSubject = CurrentValueSubject<DashConnectListing, Never>(
            DashConnectListing(scope: "test", rows: [MockDashConnectDataSource.sample(.active)], disconnected: []))
        let connectedViewModel = ConnectionsViewModel(
            dataSource: ResolvingRequestSpy(listingSubject: connectedSubject),
            featureUnavailable: false,
            usernameState: { .missing },
            now: { Self.phone })
        connectedViewModel.onURIReceived("dashpay://connect?v=2")
        XCTAssertNil(connectedViewModel.message)

        await waitUntil { connectedViewModel.hasReadRows }
        XCTAssertEqual(connectedViewModel.message?.text, ConnectionsViewModel.usernameNeededText)
    }

    func testProvedKeysWatermarkClampsTimeAndRejectsLaggingKeysAcrossIntakeAndApproval() {
        let identityId = Data(repeating: 0x33, count: 32)
        let key1 = AppConnect.PlatformKey(
            id: 1, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: 0x01, count: 20), readOnly: false, bound: nil, boundKnown: false,
            totalBudget: 100, expiresAt: 5_000, disabledAt: nil)
        let key2 = AppConnect.PlatformKey(
            id: 2, purpose: .authentication, securityLevel: .high, keyType: .ecdsaHash160,
            data: Data(repeating: 0x02, count: 20), readOnly: false, bound: nil, boundKnown: false,
            totalBudget: 200, expiresAt: 6_000, disabledAt: nil)

        var floor: [Data: AppConnect.IdentitySnapshot] = [:]
        let intake = AppConnect.IdentitySnapshot(identityId: identityId, revision: 0, keys: [key1, key2], platformTime: 2_000)
        let admittedIntake = PlatformDashConnectDataSource.admitProvedKeys(intake, against: &floor)
        XCTAssertEqual(admittedIntake?.platformTime, 2_000)

        // Approval read from a slightly lagging block with identical keys clamps platformTime forward to 2_000.
        let laggingTime = AppConnect.IdentitySnapshot(identityId: identityId, revision: 5, keys: [key1, key2], platformTime: 1_900)
        let admittedLaggingTime = PlatformDashConnectDataSource.admitProvedKeys(laggingTime, against: &floor)
        XCTAssertEqual(admittedLaggingTime?.platformTime, 2_000)
        XCTAssertEqual(admittedLaggingTime?.revision, 5)

        // Approval read missing key2 that intake already proved is rejected as behind.
        let missingKey = AppConnect.IdentitySnapshot(identityId: identityId, revision: 5, keys: [key1], platformTime: 2_100)
        XCTAssertNil(PlatformDashConnectDataSource.admitProvedKeys(missingKey, against: &floor))
    }

    func testDeferredInitialRequestWhileUsernameUnknownResumesOnceUsernameLoadsOnAppear() async {
        let spy = ResolvingRequestSpy()
        var currentState: ConnectionsViewModel.UsernameState = .unknown
        let viewModel = ConnectionsViewModel(
            dataSource: spy,
            featureUnavailable: false,
            usernameState: { currentState },
            now: { Self.phone })
        let controller = DashConnectHostingController(
            navigationController: UINavigationController(),
            viewModel: viewModel,
            uri: "dashpay://connect?v=2",
            scanned: false)

        // While username is still loading during init, intake is deferred instead of dropping the link.
        XCTAssertNil(viewModel.message)
        XCTAssertFalse(viewModel.isResolvingRequest)

        // Username finishes loading before viewDidAppear.
        currentState = .present
        controller.viewDidAppear(false)
        await waitUntil { spy.isResolutionSuspended }
        XCTAssertTrue(viewModel.isResolvingRequest)
        XCTAssertNil(viewModel.message)

        spy.releaseResolution()
        await waitUntil { viewModel.pendingRequest != nil && !viewModel.isResolvingRequest }
        XCTAssertNotNil(viewModel.pendingRequest)
    }

    func testDeferredInitialRequestWhileIdentityLoadingAsMissingResumesOnceUsernameLoadsOnAppear() async {
        let spy = ResolvingRequestSpy()
        var currentState: ConnectionsViewModel.UsernameState = .missing
        let viewModel = ConnectionsViewModel(
            dataSource: spy,
            featureUnavailable: false,
            usernameState: { currentState },
            now: { Self.phone })
        let controller = DashConnectHostingController(
            navigationController: UINavigationController(),
            viewModel: viewModel,
            uri: "dashpay://connect?v=2",
            scanned: false)

        // A `.missing` read before the screen appears (a snapshot that is read and settled, or
        // an injected state) is checked again on appearance rather than answered from `init`.
        XCTAssertNil(viewModel.message)
        XCTAssertFalse(viewModel.isResolvingRequest)

        currentState = .present
        controller.viewDidAppear(false)
        await waitUntil { spy.isResolutionSuspended }
        XCTAssertTrue(viewModel.isResolvingRequest)
        XCTAssertNil(viewModel.message)

        spy.releaseResolution()
        await waitUntil { viewModel.pendingRequest != nil && !viewModel.isResolvingRequest }
        XCTAssertNotNil(viewModel.pendingRequest)
    }

    func testSecondRequestBeforeFirstAppearanceReplacesDeferredInitialRequest() async {
        let spy = ResolvingRequestSpy()
        var currentState: ConnectionsViewModel.UsernameState = .unknown
        let viewModel = ConnectionsViewModel(
            dataSource: spy,
            featureUnavailable: false,
            usernameState: { currentState },
            now: { Self.phone })
        let controller = DashConnectHostingController(
            navigationController: UINavigationController(),
            viewModel: viewModel,
            uri: "dashpay://connect?first=1",
            scanned: false)

        // Second link arrives before viewDidAppear while username is still unknown.
        controller.handle(uri: "dashpay://connect?second=2", scanned: false)
        XCTAssertNil(viewModel.message)
        XCTAssertFalse(viewModel.isResolvingRequest)

        currentState = .present
        controller.viewDidAppear(false)
        await waitUntil { spy.isResolutionSuspended }
        XCTAssertEqual(spy.lastParsedContent, "dashpay://connect?second=2")

        spy.releaseResolution()
        await waitUntil { viewModel.pendingRequest != nil && !viewModel.isResolvingRequest }
        XCTAssertNotNil(viewModel.pendingRequest)
    }

    func testCancelPendingResolutionDropsTheLookupsResult() async {
        let spy = ResolvingRequestSpy()
        let viewModel = ConnectionsViewModel(dataSource: spy, featureUnavailable: false, now: { Self.phone })

        viewModel.onURIReceived("dashpay://connect?v=2")
        await waitUntil { spy.isResolutionSuspended }
        XCTAssertTrue(viewModel.isResolvingRequest)

        viewModel.cancelPendingResolution()
        XCTAssertFalse(viewModel.isResolvingRequest)
        spy.releaseResolution()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertNil(viewModel.pendingRequest, "cancelled resolution must not publish stale pendingRequest")
    }

    private static var platformNow: UInt64 { AppConnect.milliseconds(phone) }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
    }
}

@MainActor
final class MainTabbarMoreStackTests: XCTestCase {
    func testOnlyAWalletSwitchDropsTheMoreStack() {
        let same = MainTabbarController.isTheSameWallet
        XCTAssertTrue(same(("testnet", nil), ("testnet", "a")), "the kept wallet opening on a first launch")
        XCTAssertTrue(same(("testnet", "a"), ("testnet", "a")), "the same wallet started again")
        XCTAssertFalse(same(("testnet", "a"), ("testnet", "b")))
        XCTAssertFalse(same(("testnet", "a"), ("mainnet", "a")))
        XCTAssertFalse(same(("testnet", nil), ("mainnet", "a")))
        XCTAssertFalse(same(("devnet-a", "x"), ("devnet-b", "x")), "one seed has one wallet id on every devnet")
        XCTAssertFalse(same(("devnet-a", nil), ("devnet-b", "x")))
    }

    func testOnlyTheFirstWalletOpeningKeepsTheMoreStack() {
        func keeps(
            _ builtFor: (String, String?), _ openingsThen: Int?, _ opening: Int?, _ now: (String, String?)
        ) -> Bool {
            MainTabbarController.keepsTheMoreStack(
                builtFor: builtFor, coreOpeningsThen: openingsThen, opening: opening, now: now)
        }
        XCTAssertTrue(keeps(("testnet", nil), 0, 1, ("testnet", "a")), "the first wallet opening")
        XCTAssertTrue(
            keeps(("testnet", "a"), 0, 1, ("testnet", "a")),
            "the first opening of a wallet the host had before Core opened it")
        XCTAssertFalse(
            keeps(("testnet", nil), 0, 2, ("testnet", "b")),
            "a switch after a launch that opened a wallet without a notification")
        XCTAssertFalse(
            keeps(("testnet", "a"), 0, 2, ("testnet", "a")),
            "the same wallet started again after a silent first opening")
        XCTAssertFalse(keeps(("testnet", "a"), nil, 3, ("testnet", "a")), "built while a wallet was open")
        XCTAssertFalse(keeps(("testnet", nil), 0, nil, ("testnet", "a")), "a change not right after an opening")
        XCTAssertFalse(keeps(("testnet", "a"), 0, 1, ("testnet", "b")), "another wallet opening first")
        XCTAssertFalse(keeps(("testnet", nil), 0, 1, ("mainnet", "a")), "another chain")
        XCTAssertFalse(keeps(("testnet", nil), 0, 1, ("testnet", nil)), "no wallet opened")
    }

    func testAddingTabsKeepsTheScreensOpenOnMore() {
        let oldMenu = UIViewController()
        let connections = UIViewController()
        let more = BaseNavigationController(rootViewController: oldMenu)
        more.pushViewController(connections, animated: false)
        let newMenu = UIViewController()

        let kept = MainTabbarController.moreNavigation(menu: newMenu, keepingStackOf: more)

        XCTAssertTrue(kept === more, "the screens' own references to their navigation stay valid")
        XCTAssertEqual(kept.viewControllers, [newMenu, connections])
    }

    func testANewLayoutStartsAtTheMenu() {
        let menu = UIViewController()
        XCTAssertEqual(MainTabbarController.moreNavigation(menu: menu, keepingStackOf: nil).viewControllers, [menu])
    }
}

final class IdentityRecoveryLedgerTests: XCTestCase {
    private let context = "testnet:aa"

    func testARunThatFailsLeavesNoAnswerAndMayBeRetried() {
        var ledger = IdentityRecoveryLedger()
        XCTAssertFalse(ledger.mayRetry(context), "no run yet: the startup's own run is not raced")
        ledger.runStarted(context)
        XCTAssertFalse(ledger.hasAnswer(context))
        XCTAssertTrue(ledger.mayRetry(context), "Platform was down: a waiting login may ask again")
        XCTAssertFalse(ledger.isSettled(context))
    }

    func testAskedRetriesAreCapped() {
        var ledger = IdentityRecoveryLedger()
        ledger.runStarted(context)
        for _ in 0..<IdentityRecoveryLedger.maxAskedRetries {
            XCTAssertTrue(ledger.runStarted(context, askedRetry: true))
        }
        XCTAssertFalse(ledger.mayRetry(context))
        XCTAssertFalse(ledger.runStarted(context, askedRetry: true), "each asked run may scan the seed without a budget")
    }

    /// An asked retry counts only once it runs: one a stop, a wipe or a
    /// start's own run cancels before it starts never reaches `runStarted`,
    /// and asking alone costs nothing.
    func testARetryCancelledBeforeItRunsCostsNothing() {
        var ledger = IdentityRecoveryLedger()
        ledger.runStarted(context)
        for _ in 0..<5 { XCTAssertTrue(ledger.mayRetry(context), "asked, then cancelled before it ran") }
        for _ in 0..<IdentityRecoveryLedger.maxAskedRetries {
            XCTAssertTrue(ledger.runStarted(context, askedRetry: true))
        }
        XCTAssertFalse(ledger.mayRetry(context))
    }

    /// Two devnets are two chains: one seed's wallet id is the same on both,
    /// and neither the held login's scope nor recovery's answers may carry
    /// over.
    @MainActor
    func testTwoDevnetsAreTwoChains() {
        let key = DevnetConfiguration.devnetNameKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        let walletId = Data(repeating: 0xAB, count: 32)
        DevnetConfiguration.setDevnetName("chain-a")
        let a = (SwiftDashSDK.Network.devnet.persistenceScope,
                 DWSameSeedIdentityRecoveryCoordinator.contextKey(walletId: walletId, network: .devnet))
        DevnetConfiguration.setDevnetName("chain-b")
        let b = (SwiftDashSDK.Network.devnet.persistenceScope,
                 DWSameSeedIdentityRecoveryCoordinator.contextKey(walletId: walletId, network: .devnet))
        XCTAssertNotEqual(a.0, b.0)
        XCTAssertNotEqual(a.1, b.1)
    }

    func testASettledAnswerEndsTheRetries() {
        var ledger = IdentityRecoveryLedger()
        ledger.runStarted(context)
        ledger.settle(context, answered: true)
        XCTAssertTrue(ledger.hasAnswer(context))
        XCTAssertFalse(ledger.mayRetry(context))
    }

    func testTheRetryCapSettlesWithoutAnAnswer() {
        var ledger = IdentityRecoveryLedger()
        ledger.runStarted(context)
        ledger.settle(context, answered: false)
        XCTAssertTrue(ledger.isSettled(context), "the cap still stops the unbudgeted scan")
        XCTAssertFalse(ledger.mayRetry(context))
        XCTAssertFalse(ledger.hasAnswer(context), "an identity was found: it is not known absent")

        ledger.settle(context, answered: true)
        XCTAssertTrue(ledger.hasAnswer(context), "a later adoption that confirms the row answers it")
    }

    func testForgettingAWalletClearsItsContexts() {
        var ledger = IdentityRecoveryLedger()
        ledger.runStarted(context)
        ledger.settle("mainnet:aa", answered: false)
        ledger.runStarted("testnet:bb")
        ledger.forget { $0.hasSuffix(":aa") }
        XCTAssertFalse(ledger.mayRetry(context))
        XCTAssertFalse(ledger.isSettled("mainnet:aa"))
        XCTAssertTrue(ledger.mayRetry("testnet:bb"))
    }
}

// MARK: - A link over the Connections screen (#1517)

/// A DashConnect link that reaches an open Connections screen leaves the
/// screen's own sheet up and answers on it; anything else over the screen is
/// closed so the request can show. Driven through
/// `DashConnectHostingController.route`, the path every link takes, in a real
/// window so the approval sheet is presented the way the app presents it.
extension ConnectionsViewModelTermsTests {
    func testALinkOverTheApprovalSheetKeepsItAndSaysWhyOnIt() async throws {
        try await assertARequestOverTheApprovalSheetKeepsIt(scanned: false)
    }

    /// A code the Home scanner read takes the same route as a link.
    func testAHomeScanOverTheApprovalSheetKeepsItAndSaysWhyOnIt() async throws {
        try await assertARequestOverTheApprovalSheetKeepsIt(scanned: true)
    }

    private func assertARequestOverTheApprovalSheetKeepsIt(scanned: Bool) async throws {
        let shown = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
        let spy = LoginApprovalSpy(shown: [shown])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, openURL: { _ in }, now: { Self.phone })
        let (window, tabBar, menuNav) = try Self.connectionsWindow(viewModel: viewModel)
        defer { window.isHidden = true }

        viewModel.onURIReceived("login")
        await waitUntil(timeout: 10) { tabBar.presentedViewController != nil }
        let sheet = try XCTUnwrap(tabBar.presentedViewController, "the approval sheet never showed")
        // On screen, not still sliding in: a dismiss during the transition is not carried out.
        await waitUntil(timeout: 10) {
            !sheet.isBeingPresented && sheet.transitionCoordinator == nil && sheet.view.window != nil
        }

        Self.route("second", scanned: scanned, tabBar: tabBar, menuNav: menuNav)
        await waitUntil { viewModel.approveError != nil }
        // A sheet closed from UIKit goes after the current pass.
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertTrue(tabBar.presentedViewController === sheet, "the link closed the approval sheet")
        XCTAssertEqual(viewModel.pendingRequest, shown)
        XCTAssertEqual(viewModel.anotherRequestNote?.contains("Another DashConnect request arrived"), true)
        XCTAssertEqual(spy.parseCount, 1)
        XCTAssertFalse(viewModel.mayScan(), "the request on screen is still the one being answered")

        // Answered, the screen takes scans again.
        viewModel.denyPendingRequest(asksToReturn: false)
        XCTAssertTrue(viewModel.mayScan())
    }

    func testALinkClosesWhatAnotherFlowPutOverTheScreenAndShowsItsRequest() async throws {
        try await assertALinkCloses(presentedAs: .pageSheet)
    }

    /// A full-screen flow takes Connections out of the window; the link
    /// still closes it rather than waiting for the user to.
    func testALinkClosesAFullScreenFlowOverTheScreenAndShowsItsRequest() async throws {
        try await assertALinkCloses(presentedAs: .fullScreen)
    }

    /// The screen comes back into the window before the dismiss's completion
    /// runs. The answer the link gets there (here: the username is not read
    /// yet, so the request waits for it) stays; only an alert from before the link is cleared.
    func testALinkThatClosesAFullScreenFlowKeepsTheAnswerItGets() async throws {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .unknown }, now: { Self.phone })
        let (window, tabBar, menuNav) = try Self.connectionsWindow(viewModel: viewModel)
        defer { window.isHidden = true }

        let other = UIViewController()
        other.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in tabBar.present(other, animated: false) { done.resume() } }
        await waitUntil { menuNav.topViewController?.view.window == nil }

        Self.route("login", tabBar: tabBar, menuNav: menuNav)
        await waitUntil(timeout: 10) { other.presentingViewController == nil }
        // Past the dismiss's completion.
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertNil(other.presentingViewController, "the full-screen flow was not closed")
        XCTAssertTrue(viewModel.isWaitingForUsername, "the request no longer waits for the username")
    }

    /// An answer the link gets at once (the wallet has no username and the
    /// page lists a connection, so the refusal goes on the page) is not
    /// erased when the dismiss's completion runs after the screen is back.
    func testALinkThatClosesAFullScreenFlowKeepsAnImmediateRefusal() async throws {
        let spy = LoginApprovalSpy(shown: [Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)])
        spy.rows = [DAppConnection(
            id: Self.appId, name: "Yappr", url: "yap.pr", status: .active, updatedAt: Self.phone)]
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, usernameState: { .missing }, now: { Self.phone })
        await waitUntil { viewModel.hasReadRows }
        XCTAssertTrue(viewModel.hasConnectedOrHistory)
        let (window, tabBar, menuNav) = try Self.connectionsWindow(viewModel: viewModel)
        defer { window.isHidden = true }

        let other = UIViewController()
        other.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in tabBar.present(other, animated: false) { done.resume() } }
        await waitUntil { menuNav.topViewController?.view.window == nil }

        Self.route("login", tabBar: tabBar, menuNav: menuNav)
        await waitUntil(timeout: 10) { other.presentingViewController == nil }
        // Past the dismiss's completion.
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertNil(other.presentingViewController, "the full-screen flow was not closed")
        XCTAssertFalse(viewModel.isWaitingForUsername, "a missing username is known: nothing waits")
        XCTAssertEqual(viewModel.message?.text, ConnectionsViewModel.usernameNeededText)
        XCTAssertNil(viewModel.pendingRequest)
    }

    /// The page's own scanner is presented from the More navigation
    /// controller, not from the tab bar.
    func testALinkClosesWhatThePagePresentedFromItsNavigationAndShowsItsRequest() async throws {
        try await assertALinkCloses(presentedAs: .pageSheet, fromNavigation: true)
    }

    private func assertALinkCloses(
        presentedAs style: UIModalPresentationStyle,
        fromNavigation: Bool = false
    ) async throws {
        let shown = Self.request(platformTimeMs: Self.platformNow, expiresAt: Self.platformNow + 3_600_000)
        let spy = LoginApprovalSpy(shown: [shown])
        let viewModel = ConnectionsViewModel(
            dataSource: spy, featureUnavailable: false, openURL: { _ in }, now: { Self.phone })
        let (window, tabBar, menuNav) = try Self.connectionsWindow(viewModel: viewModel)
        defer { window.isHidden = true }

        let other = UIViewController()
        other.modalPresentationStyle = style
        let presenter: UIViewController = fromNavigation ? menuNav : tabBar
        await withCheckedContinuation { done in presenter.present(other, animated: false) { done.resume() } }
        await waitUntil { other.view.window != nil }
        if style == .fullScreen {
            await waitUntil { menuNav.topViewController?.view.window == nil }
            XCTAssertNil(menuNav.topViewController?.view.window, "a full-screen flow takes the screen out of the window")
        }

        Self.route("login", tabBar: tabBar, menuNav: menuNav)
        await waitUntil(timeout: 10) {
            viewModel.pendingRequest != nil && tabBar.presentedViewController.map { $0 !== other } == true
        }

        XCTAssertEqual(viewModel.pendingRequest, shown)
        XCTAssertNotNil(tabBar.presentedViewController, "the approval sheet never showed")
        XCTAssertFalse(tabBar.presentedViewController === other, "the other flow's screen still covers the request")
        XCTAssertNil(other.presentingViewController, "the other flow's screen was not closed")
    }

    private static func route(
        _ uri: String, scanned: Bool = false, tabBar: UITabBarController, menuNav: UINavigationController
    ) {
        DashConnectHostingController.route(
            uri, scanned: scanned, tabBar: tabBar, menuNav: menuNav, moreTabIndex: 0,
            makeScreen: { XCTFail("a second Connections screen was pushed"); return DashConnectHostingController(navigationController: menuNav) })
    }

    /// A tab bar whose only tab shows Connections on `viewModel`, in a key window.
    private static func connectionsWindow(
        viewModel: ConnectionsViewModel
    ) throws -> (UIWindow, UITabBarController, UINavigationController) {
        let menuNav = UINavigationController()
        let screen = DashConnectHostingController(navigationController: menuNav, viewModel: viewModel)
        menuNav.viewControllers = [screen]
        let tabBar = UITabBarController()
        tabBar.viewControllers = [menuNav]
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = tabBar
        window.makeKeyAndVisible()
        screen.loadViewIfNeeded()
        return (window, tabBar, menuNav)
    }
}

private final class ResolvingRequestSpy: DashConnectDataSource {
    private let lock = NSLock()
    private var storedRefreshCount = 0
    private var storedLastParsedContent: String?
    private var storedIsResolutionSuspended = false
    private var storedIsParseSuspended = false
    private var storedIsDisconnectSuspended = false
    private var resolutionGate: CheckedContinuation<Void, Never>?
    private var parseGate: CheckedContinuation<Void, Never>?
    private var disconnectGate: CheckedContinuation<Void, Never>?
    private let listingSubject: CurrentValueSubject<DashConnectListing, Never>
    var parsedResult: DashKeyRequest?
    var parseFailure: Error?
    var disconnectFailure: Error?

    init(listingSubject: CurrentValueSubject<DashConnectListing, Never> = CurrentValueSubject(
        DashConnectListing(scope: "test", rows: [], disconnected: []))) {
        self.listingSubject = listingSubject
    }

    var refreshCount: Int { lock.withLock { storedRefreshCount } }
    var lastParsedContent: String? { lock.withLock { storedLastParsedContent } }
    var isResolutionSuspended: Bool { lock.withLock { storedIsResolutionSuspended } }
    var isParseSuspended: Bool { lock.withLock { storedIsParseSuspended } }
    var isDisconnectSuspended: Bool { lock.withLock { storedIsDisconnectSuspended } }

    var listing: AnyPublisher<DashConnectListing, Never> {
        listingSubject.eraseToAnyPublisher()
    }

    func parseQR(_ content: String) async throws -> DashKeyRequest {
        lock.withLock { storedLastParsedContent = content }
        if let failure = parseFailure {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    storedIsParseSuspended = true
                    parseGate = continuation
                }
            }
            throw failure
        }
        return parsedResult ?? MockDashConnectDataSource.sampleLoginRequest
    }

    func makeConnectionRequest(from loginRequest: DashKeyRequest) async -> ConnectionRequest {
        await withCheckedContinuation { continuation in
            lock.withLock {
                storedIsResolutionSuspended = true
                resolutionGate = continuation
            }
        }
        return ConnectionRequest(loginRequest: loginRequest)
    }

    func approveLogin(_ request: DashKeyRequest, consent: ConnectionRequest) async throws -> DAppConnection {
        MockDashConnectDataSource.sample(.active)
    }

    func disconnect(id: String, scope: String?) async throws -> DashConnectDisconnectResult {
        if let failure = disconnectFailure {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    storedIsDisconnectSuspended = true
                    disconnectGate = continuation
                }
            }
            throw failure
        }
        return DashConnectDisconnectResult()
    }
    func remove(id: String, scope: String?) async {}

    func refreshConnections() async {
        lock.withLock { storedRefreshCount += 1 }
    }

    func releaseDisconnect() {
        let gate: CheckedContinuation<Void, Never>? = lock.withLock {
            let current = disconnectGate
            disconnectGate = nil
            storedIsDisconnectSuspended = false
            return current
        }
        gate?.resume()
    }

    func releaseResolution() {
        let gate: CheckedContinuation<Void, Never>? = lock.withLock {
            let current = resolutionGate
            resolutionGate = nil
            storedIsResolutionSuspended = false
            return current
        }
        gate?.resume()
    }

    func releaseParse() {
        let gate: CheckedContinuation<Void, Never>? = lock.withLock {
            let current = parseGate
            parseGate = nil
            storedIsParseSuspended = false
            return current
        }
        gate?.resume()
    }
}
