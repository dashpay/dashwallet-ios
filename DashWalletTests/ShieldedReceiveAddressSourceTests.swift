//
//  ShieldedReceiveAddressSourceTests.swift
//  DashWalletTests
//

@testable import dashpay
import XCTest

/// The SDK-backed source maps the SDK's fresh / default address results to
/// `ShieldedReceiveAddress` and encodes for the running network. Addresses
/// here are random bytes, never a real wallet's address.
@MainActor
final class ShieldedReceiveAddressSourceTests: XCTestCase {
    private struct Failure: Error {}

    private let walletId = Data(repeating: 7, count: 32)

    private static func randomRaw() -> Data {
        Data((0..<43).map { _ in UInt8.random(in: 0...255) })
    }

    private func source(
        fresh: @escaping (Data) throws -> Data?,
        defaultAddress: @escaping (Data) throws -> Data? = { _ in XCTFail("default not expected"); return nil },
        isMainnet: @escaping () -> Bool? = { false }
    ) -> SDKShieldedReceiveAddressSource {
        SDKShieldedReceiveAddressSource(
            freshAddress: fresh,
            defaultAddress: defaultAddress,
            isMainnet: isMainnet)
    }

    func testFreshBytesMapToFreshEncodedAddress() {
        let raw = Self.randomRaw()
        let result = source(fresh: { _ in raw }).receiveAddress(walletId: walletId)
        let expected = SDKShieldedReceiveAddressSource.encode(raw: raw, mainnet: false)
        XCTAssertEqual(result, expected.map(ShieldedReceiveAddress.fresh))
        XCTAssertNotEqual(result, .unavailable)
    }

    func testUnboundFreshMapsToNotReadyWithoutFallback() {
        let result = source(fresh: { _ in nil }).receiveAddress(walletId: walletId)
        XCTAssertEqual(result, .notReady)
    }

    func testFreshThrowFallsBackToDefaultAddress() {
        let raw = Self.randomRaw()
        let result = source(
            fresh: { _ in throw Failure() },
            defaultAddress: { _ in raw }).receiveAddress(walletId: walletId)
        let expected = SDKShieldedReceiveAddressSource.encode(raw: raw, mainnet: false)
        XCTAssertEqual(result, expected.map(ShieldedReceiveAddress.fallback))
        XCTAssertNotEqual(result, .unavailable)
    }

    func testFreshThrowAndNoDefaultMapsToUnavailable() {
        let result = source(
            fresh: { _ in throw Failure() },
            defaultAddress: { _ in nil }).receiveAddress(walletId: walletId)
        XCTAssertEqual(result, .unavailable)
    }

    func testFreshThrowAndDefaultThrowMapsToUnavailable() {
        let result = source(
            fresh: { _ in throw Failure() },
            defaultAddress: { _ in throw Failure() }).receiveAddress(walletId: walletId)
        XCTAssertEqual(result, .unavailable)
    }

    func testUnknownNetworkMapsToNotReady() {
        let raw = Self.randomRaw()
        let result = source(fresh: { _ in raw }, isMainnet: { nil }).receiveAddress(walletId: walletId)
        XCTAssertEqual(result, .notReady)
    }

    func testEncodingUsesTheRunningNetworkHrp() {
        let raw = Self.randomRaw()
        let mainnet = source(fresh: { _ in raw }, isMainnet: { true }).receiveAddress(walletId: walletId)
        let testnet = source(fresh: { _ in raw }, isMainnet: { false }).receiveAddress(walletId: walletId)
        guard case .fresh(let main) = mainnet, case .fresh(let test) = testnet else {
            return XCTFail("expected fresh addresses, got \(mainnet) / \(testnet)")
        }
        XCTAssertTrue(main.hasPrefix("dash1"), "mainnet HRP")
        XCTAssertTrue(test.hasPrefix("tdash1"), "testnet HRP")
    }

    func testCallsTheSDKWithTheGivenWalletId() {
        var seen: Data?
        _ = source(fresh: { id in seen = id; return nil }).receiveAddress(walletId: walletId)
        XCTAssertEqual(seen, walletId)
    }
}
