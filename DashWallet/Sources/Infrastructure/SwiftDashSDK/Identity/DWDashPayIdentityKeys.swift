//
//  DWDashPayIdentityKeys.swift
//  DashWallet
//
//  Shared DashPay identity-key policy for registration-time creation
//  and the lazy IdentityUpdate fallback.
//

import Foundation
import SwiftDashSDK

enum DWDashPayIdentityKeys {

    /// DashPay system contract id — `dashpay_contract::ID_BYTES` in
    /// the platform repo (base58
    /// `Bwr4WHCPz5rFVAD87RqTs3izo4zpzwsEdKPWUT1NS1C7`).
    static let dashPayContractId = Data([
        162, 161, 180, 172, 111, 239, 34, 234,
        42, 26, 104, 232, 18, 54, 68, 179,
        87, 135, 95, 107, 65, 44, 24, 16,
        146, 129, 193, 70, 231, 178, 113, 188,
    ])

    static let contactRequestDocumentType = "contactRequest"

    struct KeySpecification: Equatable, Sendable {
        let keyId: UInt32
        let purpose: KeyPurpose
        let keyType: KeyType = .ecdsaSecp256k1
        let securityLevel: SecurityLevel = .medium

        var contractBounds: ManagedPlatformWallet.ContractBounds {
            .singleContractDocumentType(
                id: DWDashPayIdentityKeys.dashPayContractId,
                documentTypeName: DWDashPayIdentityKeys.contactRequestDocumentType)
        }
    }

    enum KeyError: LocalizedError {
        case noIdentityRow
        case derivationMismatch
        case keychainWriteFailed

        var errorDescription: String? {
            switch self {
            case .noIdentityRow:
                return String(localized: "No DashPay identity is registered", comment: "DashPay")
            case .derivationMismatch:
                return String(localized: "Derived key didn't match its public key — refusing to broadcast.", comment: "DashPay identity key error")
            case .keychainWriteFailed:
                return String(localized: "Could not persist new key to the iOS Keychain — aborted before broadcast.", comment: "DashPay identity key error")
            }
        }
    }

    /// The classical pair a new identity registers after `keySet`, the keys
    /// the SDK decided for the network's protocol version: an ENCRYPTION and
    /// a DECRYPTION key at the two ids after the highest one in the set.
    /// Empty where the SDK refuses the pair in a new identity (protocol
    /// version 16 on), which it answers with the set.
    static func registrationSpecifications(
        after keySet: ManagedPlatformWallet.NewIdentityKeySet
    ) -> [KeySpecification] {
        guard keySet.takesClassicalDashPayKeys else { return [] }
        let firstKeyId = keySet.keys.map(\.keyId).max().map { $0 + 1 } ?? 0
        return [
            KeySpecification(keyId: firstKeyId, purpose: .encryption),
            KeySpecification(keyId: firstKeyId + 1, purpose: .decryption),
        ]
    }

    /// Every key a new identity at `identityIndex` registers: the set the SDK
    /// decides at the protocol version the network proves now, and the
    /// classical DashPay pair where that version takes it. The private keys
    /// are in the Keychain when this returns. Asks the network, sends nothing.
    @MainActor
    static func prepareRegistrationKeys(
        wallet: ManagedPlatformWallet,
        identityIndex: UInt32,
        network: Network
    ) async throws -> [ManagedPlatformWallet.IdentityPubkey] {
        let keySet = try await wallet.prePersistIdentityKeysForRegistration(identityIndex: identityIndex)
        return keySet.keys + (try deriveAndPersist(
            wallet: wallet,
            identityIdString: "",
            identityIndex: identityIndex,
            specifications: registrationSpecifications(after: keySet),
            network: network))
    }

    /// Match Platform's recipient-key selector: prefer DECRYPTION,
    /// but accept ENCRYPTION for the established mobile cohort.
    ///
    /// `nil` means the key query was unavailable and callers must
    /// leave the identity actionable so the send path can surface the
    /// authoritative error.
    static func recipientEligibility(from keys: [[String: Any]]?) -> Bool? {
        guard let keys else { return nil }
        return keys.contains { key in
            guard (key["type"] as? Int) == Int(KeyType.ecdsaSecp256k1.rawValue) else {
                return false
            }
            guard key["disabledAt"] == nil || key["disabledAt"] is NSNull else {
                return false
            }
            guard let purpose = key["purpose"] as? Int else { return false }
            return purpose == Int(KeyPurpose.decryption.rawValue)
                || purpose == Int(KeyPurpose.encryption.rawValue)
        }
    }

    /// Derive, validate, and Keychain-persist the requested DashPay
    /// keys, then return the public rows for IdentityCreate or
    /// IdentityUpdate.
    ///
    /// `identityIdString` is empty before IdentityCreate. The SDK
    /// persister replaces that placeholder once the identity lands;
    /// update flows pass the existing identity's base58 id.
    @MainActor
    static func deriveAndPersist(
        wallet: ManagedPlatformWallet,
        identityIdString: String,
        identityIndex: UInt32,
        specifications: [KeySpecification],
        network: Network
    ) throws -> [ManagedPlatformWallet.IdentityPubkey] {
        var rows: [ManagedPlatformWallet.IdentityPubkey] = []
        rows.reserveCapacity(specifications.count)

        for specification in specifications {
            let preview = try wallet.deriveIdentityAuthKeyAtSlot(
                identityIndex: identityIndex,
                keyId: specification.keyId,
                network: network)

            guard KeyValidation.validatePrivateKeyForPublicKey(
                privateKeyHex: preview.privateKeyData.toHexString(),
                publicKeyHex: preview.publicKeyHex,
                keyType: specification.keyType,
                network: network)
            else {
                throw KeyError.derivationMismatch
            }

            let pubKeyHashHex = SwiftDashSDK.KeychainManager.computePublicKeyHashHex(
                preview.publicKeyData)
            let metadata = IdentityPrivateKeyMetadata(
                identityId: identityIdString,
                keyId: specification.keyId,
                walletId: wallet.walletId.toHexString(),
                identityIndex: identityIndex,
                keyIndex: specification.keyId,
                derivationPath: preview.derivationPath,
                publicKey: preview.publicKeyHex,
                publicKeyHash: pubKeyHashHex,
                keyType: specification.keyType.rawValue,
                purpose: specification.purpose.rawValue,
                securityLevel: specification.securityLevel.rawValue)
            guard KeychainManager.shared.storeIdentityPrivateKey(
                preview.privateKeyData,
                derivationPath: preview.derivationPath,
                metadata: metadata) != nil
            else {
                throw KeyError.keychainWriteFailed
            }

            rows.append(ManagedPlatformWallet.IdentityPubkey(
                keyId: specification.keyId,
                keyType: specification.keyType,
                purpose: specification.purpose,
                securityLevel: specification.securityLevel,
                pubkeyBytes: preview.publicKeyData,
                contractBounds: specification.contractBounds))
        }

        return rows
    }
}
