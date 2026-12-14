import XCTest
@testable import dashpay

final class DashConnectDataSourceTests: XCTestCase {
    func testParseQRRefusesEveryLegacyUri() async {
        for uri in DashConnectUriTests.legacyUris {
            await XCTAssertThrowsErrorAsync({
                try await MockDashConnectDataSource().parseQR(" \(uri)\n")
            }) { error in
                XCTAssertEqual(error as? AppConnect.Refusal, AppConnect.legacyCodeRefusal, uri)
            }
        }
    }

    func testParseQRRejectsJunkPayloads() async {
        let dataSource = MockDashConnectDataSource()
        let invalidPayloads = [
            "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kg3g4ty",
            "hello world",
            "",
        ]

        for payload in invalidPayloads {
            await XCTAssertThrowsErrorAsync({
                try await dataSource.parseQR(payload)
            }) { error in
                XCTAssertEqual(error as? DashConnectMockError, .notDashConnectQrCode)
            }
        }
    }

    func testMakeConnectionRequestCarriesExistingConnectionForMatchingContract() async {
        let existing = MockDashConnectDataSource.sample(.active)
        let dataSource = MockDashConnectDataSource(initial: [existing])

        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)

        XCTAssertEqual(request.existingConnection, existing)
    }

    func testMakeConnectionRequestCarriesAConfirmingConnection() async {
        let existing = MockDashConnectDataSource.sample(.confirming)
        let dataSource = MockDashConnectDataSource(initial: [existing])

        let request = await dataSource.makeConnectionRequest(from: MockDashConnectDataSource.sampleLoginRequest)

        XCTAssertEqual(request.existingConnection, existing)
    }

    func testApprovingSameAppTwiceReplacesExistingRow() async throws {
        // Captured relative to now rather than hard-coded: a fixed 2026 date
        // makes the assertion fail on any machine whose clock is set earlier.
        let initialDate = Date().addingTimeInterval(-60)
        let existing = DAppConnection(
            id: MockDashConnectDataSource.sample(.confirming).id,
            name: "Yappr",
            url: "yap.pr",
            status: .confirming,
            updatedAt: initialDate
        )
        let dataSource = MockDashConnectDataSource(initial: [existing])

        _ = try await dataSource.approveLogin(
            MockDashConnectDataSource.sampleLoginRequest, consent: MockDashConnectDataSource.sampleRequest)

        XCTAssertEqual(dataSource.connectionsSnapshot.count, 1)
        XCTAssertEqual(dataSource.connectionsSnapshot.first?.id, existing.id)
        XCTAssertTrue((dataSource.connectionsSnapshot.first?.updatedAt ?? .distantPast) > initialDate)
    }

    private func XCTAssertThrowsErrorAsync<T>(
        _ expression: () async throws -> T,
        _ handler: (Error) -> Void
    ) async {
        do {
            _ = try await expression()
            XCTFail("Expected error to be thrown")
        } catch {
            handler(error)
        }
    }
}

// MARK: - The name shown is the label the request gives, with no website

extension DashConnectDataSourceTests {
    /// Yappr's data contract on testnet, taken from a real login QR.
    private static let yapprContractId = Data([
        0xc8, 0xb1, 0x02, 0xb5, 0x6e, 0xa7, 0xbb, 0xac,
        0xf7, 0x72, 0xd8, 0x36, 0x23, 0xf8, 0xd1, 0x8c,
        0x53, 0xae, 0xf2, 0x07, 0x66, 0x59, 0x9a, 0xc6,
        0x82, 0xb6, 0xa0, 0x19, 0xf2, 0x9d, 0x35, 0x3e
    ])

    private func makeLoginRequest(contractId: Data, label: String) throws -> DashKeyRequest {
        DashKeyRequest(
            appEphemeralPubKey: try Secp256k1.compressedPublicKey(privateKey: Data(repeating: 0x01, count: 32)),
            contractId: contractId,
            label: label,
            network: .testnet
        )
    }

    /// The wallet knows no app of its own: even Yappr's contract shows the
    /// label its request gives, with no website.
    func testEveryContractShowsTheLabelItsRequestGives() throws {
        let request = try makeLoginRequest(
            contractId: Self.yapprContractId,
            label: " anything at all "
        )

        let connectionRequest = ConnectionRequest(loginRequest: request)

        XCTAssertEqual(connectionRequest.appContractId, "EWR695MsqPUuW8EnTbYzD4KybNQD5n7CUDWydJYNg63F")
        XCTAssertEqual(connectionRequest.appLabel, "anything at all")
        XCTAssertEqual(connectionRequest.appUrl, "")
    }
}
