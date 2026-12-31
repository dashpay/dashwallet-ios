//
//  NewIdentityRegistrationKeysTests.swift
//  DashWalletTests
//

import Foundation
@testable import SwiftDashSDK
import SwiftData
import XCTest
@testable import dashpay

/// The keys a registration hands to the SDK, for the classical set (before
/// protocol version 16) and the post-quantum one (from 16), and the resume
/// and restore paths that depend on them.
@MainActor
final class NewIdentityRegistrationKeysTests: XCTestCase {
    private typealias Policy = PlatformPaymentIdentityFundingPolicy
    private typealias Coordinator = DWIdentityRegistrationCoordinator
    private typealias KeySet = ManagedPlatformWallet.NewIdentityKeySet
    private typealias Pubkey = ManagedPlatformWallet.IdentityPubkey

    /// Four classical keys, as the SDK returns them before protocol version 16.
    private let classicalSet = KeySet(
        keys: [
            key(0, .ecdsaSecp256k1, .authentication, .master),
            key(1, .ecdsaSecp256k1, .authentication, .critical),
            key(2, .ecdsaSecp256k1, .authentication, .high),
            key(3, .ecdsaSecp256k1, .transfer, .critical),
        ],
        takesClassicalDashPayKeys: true)

    /// Four signing keys and the two key exchange keys, as from version 16.
    private let postQuantumSet = KeySet(
        keys: [
            key(0, .mlDsa65, .authentication, .master),
            key(1, .mlDsa65, .authentication, .critical),
            key(2, .mlDsa65, .authentication, .high),
            key(3, .mlDsa65, .transfer, .critical),
            key(4, .mlKem768EcdhP384, .decryption, .medium),
            key(5, .mlDsa65EcdsaP384, .authentication, .high),
        ],
        takesClassicalDashPayKeys: false)

    private static func key(
        _ id: UInt32, _ type: KeyType, _ purpose: KeyPurpose, _ level: SecurityLevel
    ) -> Pubkey {
        Pubkey(
            keyId: id, keyType: type, purpose: purpose, securityLevel: level,
            pubkeyBytes: Data(repeating: UInt8(id + 1), count: 33))
    }

    // MARK: - The classical DashPay pair

    func testTheClassicalSetIsFollowedByTheDashPayPair() {
        let pair = DWDashPayIdentityKeys.registrationSpecifications(after: classicalSet)

        XCTAssertEqual(pair.map(\.keyId), [4, 5])
        XCTAssertEqual(pair.map(\.purpose), [.encryption, .decryption])
        XCTAssertTrue(pair.allSatisfy { $0.keyType == .ecdsaSecp256k1 && $0.securityLevel == .medium })
        XCTAssertTrue(pair.allSatisfy {
            $0.contractBounds == .singleContractDocumentType(
                id: DWDashPayIdentityKeys.dashPayContractId, documentTypeName: "contactRequest")
        })
    }

    func testThePostQuantumSetGetsNoClassicalPair() {
        XCTAssertEqual(DWDashPayIdentityKeys.registrationSpecifications(after: postQuantumSet), [])
    }

    /// The pair's place follows the set, whatever its size, and whether it is
    /// added follows the SDK's answer, never the keys.
    func testThePairFollowsTheSetAndTheSDKsAnswer() {
        let sixTakingThePair = KeySet(keys: postQuantumSet.keys, takesClassicalDashPayKeys: true)
        XCTAssertEqual(
            DWDashPayIdentityKeys.registrationSpecifications(after: sixTakingThePair).map(\.keyId), [6, 7])

        let classicalRefusingThePair = KeySet(keys: classicalSet.keys, takesClassicalDashPayKeys: false)
        XCTAssertEqual(DWDashPayIdentityKeys.registrationSpecifications(after: classicalRefusingThePair), [])
    }

    // MARK: - Resuming a paid Core lock

    private final class RecordingWallet: IdentityLockResuming {
        struct Resume {
            let txid: Data
            let vout: UInt32
            let identityIndex: UInt32
            let keys: [Pubkey]
        }

        let walletId = Data([1])
        var platformIdentity: Identifier?
        /// What the resume throws, after which Platform has `identityAfterRefusal`.
        var refusal: PlatformWalletError?
        var identityAfterRefusal: Identifier?
        private(set) var resumes: [Resume] = []

        func loadIdentity(atIndex identityIndex: UInt32) async throws -> Identifier? { platformIdentity }

        func resumeIdentityWithAssetLock(
            outPointTxid: Data, outPointVout: UInt32, identityIndex: UInt32,
            identityPubkeys: [Pubkey], signer: KeychainSigner
        ) async throws -> (Identifier, Void) {
            resumes.append(.init(
                txid: outPointTxid, vout: outPointVout, identityIndex: identityIndex, keys: identityPubkeys))
            if let refusal {
                platformIdentity = identityAfterRefusal
                throw refusal
            }
            return (Data([7]), ())
        }
    }

    private func recover(_ wallet: RecordingWallet, keys: [Pubkey]) async throws -> Identifier {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let suite = "NewIdentityRegistrationKeys-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var collaborators = Coordinator.Collaborators.production
        collaborators.shieldedFailureStore = ShieldedChargedFailureStore(defaults: defaults)
        return try await Coordinator(collaborators: collaborators).recoverIdentity(
            from: .init(outPointHex: String(repeating: "00", count: 31) + "ab:1", statusRaw: 2),
            wallet: wallet, network: .testnet, pubkeys: keys,
            signer: KeychainSigner(modelContainer: container, network: .testnet),
            modelContainer: container)
    }

    /// The same lock is resumed with the keys prepared for this attempt, all
    /// of them and in order, whichever set the network takes by now.
    func testAnInterruptedRegistrationResumesItsLockWithTheNewKeySet() async throws {
        for keySet in [classicalSet, postQuantumSet] {
            let wallet = RecordingWallet()

            let identityId = try await recover(wallet, keys: keySet.keys)

            XCTAssertEqual(identityId, Data([7]))
            XCTAssertEqual(wallet.resumes.count, 1)
            let resume = try XCTUnwrap(wallet.resumes.first)
            XCTAssertEqual(resume.keys, keySet.keys)
            XCTAssertEqual(resume.txid, Data([0xab]) + Data(count: 31), "wire order")
            XCTAssertEqual(resume.vout, 1)
            XCTAssertEqual(resume.identityIndex, Coordinator.pinnedIdentityIndex)
        }
    }

    /// The interrupted attempt had already created the identity: the lock is
    /// spent, so nothing is submitted.
    func testAnIdentityAlreadyOnPlatformIsTakenInsteadOfResuming() async throws {
        let wallet = RecordingWallet()
        wallet.platformIdentity = Data([9])

        let identityId = try await recover(wallet, keys: postQuantumSet.keys)

        XCTAssertEqual(identityId, Data([9]))
        XCTAssertTrue(wallet.resumes.isEmpty)
    }

    /// The earlier registration may still create the identity: nothing is
    /// tried again, and the screens treat it as sent.
    func testAnUnsettledEarlierRegistrationIsAnUnconfirmedOne() async throws {
        let wallet = RecordingWallet()
        wallet.refusal = .pendingOperationInProgress(operationId: Data([1]), payment: notSent)

        await assertUnconfirmed { try await self.recover(wallet, keys: self.postQuantumSet.keys) }

        XCTAssertEqual(wallet.resumes.count, 1)
    }

    /// The SDK says once that an earlier registration went through: its
    /// identity is taken, and no second one is paid for.
    func testAnExecutedEarlierRegistrationGivesItsIdentity() async throws {
        let wallet = RecordingWallet()
        wallet.refusal = .earlierOperationExecuted(operationId: Data([1]), payment: notSent)
        wallet.identityAfterRefusal = Data([9])

        let identityId = try await recover(wallet, keys: postQuantumSet.keys)

        XCTAssertEqual(identityId, Data([9]))
        XCTAssertEqual(wallet.resumes.count, 1)
    }

    func testAnExecutedEarlierRegistrationWhoseIdentityIsNotFoundIsUnconfirmed() async throws {
        let wallet = RecordingWallet()
        wallet.refusal = .earlierOperationExecuted(operationId: Data([1]), payment: notSent)

        await assertUnconfirmed { try await self.recover(wallet, keys: self.postQuantumSet.keys) }
    }

    /// Only an identity this call paid for counts as funded for the request.
    func testOnlyARegistrationThatWentThroughNowIsFundedNow() async throws {
        let wallet = RecordingWallet()
        wallet.platformIdentity = Data([9])

        let registered = try await Coordinator.registeringBesideEarlier(on: wallet) { Data([7]) }
        let found = try await Coordinator.registeringBesideEarlier(on: wallet) {
            throw PlatformWalletError.earlierOperationExecuted(operationId: Data([1]), payment: self.notSent)
        }

        XCTAssertEqual(registered.identityId, Data([7]))
        XCTAssertTrue(registered.fundedNow)
        XCTAssertEqual(found.identityId, Data([9]))
        XCTAssertFalse(found.fundedNow)
    }

    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)

    private func assertUnconfirmed(
        _ register: () async throws -> Identifier, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let identityId = try await register()
            XCTFail("gave \(identityId as NSData)", file: file, line: line)
        } catch {
            XCTAssertEqual(
                (error as? Coordinator.CoordinatorError)?.isSubmissionUnconfirmed, true, "\(error)", file: file, line: line)
        }
    }

    // MARK: - Signing after a restore from the seed

    private final class SeedStorage: WalletStorage {
        let mnemonic: String?

        init(mnemonic: String?) {
            self.mnemonic = mnemonic
            super.init()
        }

        override func retrieveMnemonicUTF8Bytes(for walletId: Data) throws -> Data {
            guard let mnemonic else { throw WalletStorageError.mnemonicNotFound }
            return Data(mnemonic.utf8)
        }

        override func retrievePassphraseUTF8Bytes(for walletId: Data) throws -> Data? { nil }
        override func mnemonicAvailability(for walletId: Data) -> MnemonicAvailability {
            mnemonic == nil ? .absent : .present
        }
    }

    /// Public keys of the BIP-39 test mnemonic at `m/9'/1'/5'/0'/0'/0'/n'`,
    /// n = 0…3, computed apart from the SDK.
    private let restoredPublicKeys = [
        "03a00f4853081aeb8c9debe37267303fa133bd7f6678bfb3299dfa001bfd0341db",
        "03280859fd14d1b8a7a75d918dd0a1bf922be5af7eff9aafa26f446ea5f16da616",
        "02cb109b54e542efbb86f3e5ba1d6a2da97d02cc4de0c706c23ab8ddb53ff7fe3e",
        "02711df617d984f97ad43dfb5eab5e780055f4a4dd68a1d95fe708ae1e9c9e17aa",
    ]

    /// An existing identity registers a name without preparing its keys again:
    /// a restore stores the rows discovery finds, with no private key, and the
    /// signer signs for each of them from the 12 words alone.
    func testARestoredIdentitySignsFromTheSeedWithNoStoredPrivateKey() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let walletId = Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) })
        let context = ModelContext(container)
        context.insert(PersistentWallet(walletId: walletId, network: .testnet))
        try context.save()

        // What the SDK's identity discovery reports for a found identity.
        let handler = PlatformWalletPersistenceHandler(modelContainer: container, network: .testnet)
        handler.beginChangeset(walletId: walletId)
        try handler.persistIdentityKeys(
            walletId: walletId,
            upserts: zip(classicalSet.keys, restoredPublicKeys).map { role, hex in
                .init(
                    identityId: Data(repeating: 0xC1, count: 32), keyId: role.keyId,
                    purpose: role.purpose.rawValue, securityLevel: role.securityLevel.rawValue,
                    keyType: role.keyType.rawValue, readOnly: false, disabledAt: nil,
                    totalBudget: nil, expiresAt: nil, publicKeyData: Data(hexString: hex) ?? Data(),
                    publicKeyHash: Data(repeating: 3, count: 20), walletId: walletId,
                    derivationIndices: (identityIndex: 0, keyIndex: role.keyId), contractBounds: nil)
            },
            removed: [])
        _ = handler.endChangeset(walletId: walletId, success: true)

        let rows = try ModelContext(container).fetch(FetchDescriptor<PersistentPublicKey>())
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.privateKeyKeychainIdentifier == nil })

        let keychain = KeychainManager(serviceName: "org.dashfoundation.tests.\(UUID().uuidString)")
        let words = Array(repeating: "abandon", count: 11) + ["about"]
        let signer = KeychainSigner(
            modelContainer: container, network: .testnet, keychain: keychain,
            storage: SeedStorage(mnemonic: words.joined(separator: " ")))
        let withoutSeed = KeychainSigner(
            modelContainer: container, network: .testnet, keychain: keychain, storage: SeedStorage(mnemonic: nil))
        for hex in restoredPublicKeys {
            let publicKey = try XCTUnwrap(Data(hexString: hex))
            let type = KeyType.ecdsaSecp256k1.rawValue
            XCTAssertTrue(signer.canSign(publicKey: publicKey, keyType: type))
            XCTAssertEqual(
                try signer.signOnDemand(publicKey: publicKey, keyType: type, data: Data("name".utf8)).get().count, 65)
            // The signature came from the words: without them nothing signs.
            XCTAssertThrowsError(
                try withoutSeed.signOnDemand(publicKey: publicKey, keyType: type, data: Data("name".utf8)).get())
        }
    }

    // MARK: - Registration funded from Platform addresses

    private func candidate(_ hashByte: UInt8, _ balance: UInt64) -> Policy.Candidate {
        .init(addressType: 0, hash: Data(repeating: hashByte, count: 20), balance: balance)
    }

    /// A reserve above the classical one, as post-quantum keys need.
    private let largerReserve: UInt64 = 600_000_000

    func testALargerReserveRaisesWhatANewIdentityNeeds() {
        let between = [candidate(1, 3_400_000_000)]
        XCTAssertTrue(Policy.canFund(candidates: between, fundingDuffs: 3_000_000))
        XCTAssertFalse(Policy.canFund(
            candidates: between, fundingDuffs: 3_000_000, feeReserveCredits: largerReserve))

        let toAdd = Policy.amountToAddDuffs(
            candidates: between, nextReceive: between[0], fundingDuffs: 3_000_000, feeReserveCredits: largerReserve)
        XCTAssertEqual(toAdd, 200_000)
    }

    func testTheReserveIsTheClassicalOneUntilTheNetworkTakesPostQuantumKeys() async {
        var minimum: UInt64?
        var fails = false
        var scope = "testnet"
        let reserve = NewIdentityFeeReserve(source: {
            (scope, {
                if fails { throw CancellationError() }
                return minimum
            })
        })
        XCTAssertEqual(reserve.credits, Policy.feeHeadroomCredits)

        await reserve.refresh()
        XCTAssertEqual(reserve.credits, Policy.feeHeadroomCredits)

        minimum = largerReserve
        await reserve.refresh()
        XCTAssertEqual(reserve.credits, largerReserve)

        fails = true
        await reserve.refresh()
        XCTAssertEqual(reserve.credits, largerReserve, "A failed read keeps the last figure")

        scope = "mainnet"
        XCTAssertEqual(reserve.credits, Policy.feeHeadroomCredits, "Another network's figure is not used")
    }

    private func failure(
        _ error: Error, balance: UInt64
    ) -> (required: UInt64, available: UInt64)? {
        let reported = Coordinator.addressFundedCreateFailure(
            error, candidates: [candidate(1, balance)], totalCredits: balance,
            fundingDuffs: 3_000_000, feeReserveCredits: largerReserve)
        guard case Coordinator.CoordinatorError.insufficientPlatformCredits(let required, let available) = reported
        else { return nil }
        return (required, available)
    }

    func testASelectionTheSDKRefusedOverALowBalanceIsReportedAsThat() throws {
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
        let refused = PlatformWalletError.unknown("no covering selection", payment: notSent)

        let reported = try XCTUnwrap(failure(refused, balance: 3_400_000_000))
        XCTAssertEqual(reported.required, 3_600_000_000)
        XCTAssertEqual(reported.available, 3_400_000_000)
        XCTAssertNil(failure(refused, balance: 5_000_000_000), "The balance is enough: another refusal")
    }

    func testAFailureThatMayHaveBeenSentIsNeverALowBalance() {
        XCTAssertNil(failure(
            PlatformWalletError.unknown("lost", payment: .maybeSent), balance: 1_000_000_000))
        XCTAssertNil(failure(PlatformWalletError.unknown("unclassified"), balance: 1_000_000_000))
    }
}
