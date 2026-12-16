//
//  DashPayIdentityKeysTests.swift
//  DashWalletTests
//

import Foundation
import SwiftDashSDK
import XCTest
@testable import dashpay

final class DashPayIdentityKeysTests: XCTestCase {

    func testRecipientWithBothKeysIsEligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .encryption),
                key(purpose: .decryption),
            ]),
            true)
    }

    func testEncryptionOnlyMobileRecipientIsEligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .encryption),
            ]),
            true)
    }

    func testDecryptionOnlyRecipientIsEligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .decryption),
            ]),
            true)
    }

    func testRecipientWithNeitherCompatiblePurposeIsIneligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .authentication),
                key(purpose: .transfer),
            ]),
            false)
    }

    func testDisabledCompatibleKeyIsIneligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .encryption, disabledAt: 42),
            ]),
            false)
    }

    func testNonECDSACompatiblePurposeIsIneligible() {
        XCTAssertEqual(
            DWDashPayIdentityKeys.recipientEligibility(from: [
                key(purpose: .decryption, keyType: .bls12_381),
            ]),
            false)
    }

    func testUnavailableQueryRemainsUnknown() {
        XCTAssertNil(DWDashPayIdentityKeys.recipientEligibility(from: nil))
    }

    private func key(
        purpose: KeyPurpose,
        keyType: KeyType = .ecdsaSecp256k1,
        disabledAt: Int? = nil
    ) -> [String: Any] {
        var key: [String: Any] = [
            "purpose": Int(purpose.rawValue),
            "type": Int(keyType.rawValue),
        ]
        if let disabledAt {
            key["disabledAt"] = disabledAt
        }
        return key
    }
}
