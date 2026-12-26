//
//  WalletWipeSerialExecutorTests.swift
//  DashWalletTests
//
//  Regression coverage for the reinstall Delete race: the SDK wallet wipe and
//  successful PIN commit are queued together. The transition barrier must
//  never fire before that queued operation finishes.
//

import SwiftDashSDK
import XCTest
@testable import dashpay

private enum WalletLifecycleTestError: Error {
    case walletDeletion
    case mnemonicPersistence
    case walletCreation
}

final class WalletWipeSerialExecutorTests: XCTestCase {
    func testIdleNotificationWaitsForPreviouslyQueuedWipe() {
        let executor = WalletWipeSerialExecutor(
            label: "org.dashfoundation.dash.wallet-wiper-tests.\(UUID().uuidString)")
        let wipeStarted = expectation(description: "wipe started")
        let wipeFinished = expectation(description: "wipe finished")
        let completionCalled = expectation(description: "completion called")
        let releaseWipe = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var events: [String] = []

        executor.enqueue {
            lock.lock()
            events.append("wipe-started")
            lock.unlock()
            wipeStarted.fulfill()

            releaseWipe.wait()

            lock.lock()
            events.append("wipe-finished")
            lock.unlock()
            wipeFinished.fulfill()
            return true
        }

        wait(for: [wipeStarted], timeout: 1)

        executor.notifyWhenIdle(on: .global(qos: .userInitiated)) { succeeded in
            lock.lock()
            events.append(succeeded ? "completion-success" : "completion-failure")
            lock.unlock()
            completionCalled.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
            releaseWipe.signal()
        }
        wait(for: [wipeFinished, completionCalled], timeout: 1)

        lock.lock()
        let recordedEvents = events
        lock.unlock()
        XCTAssertEqual(recordedEvents, ["wipe-started", "wipe-finished", "completion-success"])
    }

    func testIdleNotificationPropagatesWipeFailure() {
        let executor = WalletWipeSerialExecutor(
            label: "org.dashfoundation.dash.wallet-wiper-tests.\(UUID().uuidString)")
        let completionCalled = expectation(description: "completion called")

        executor.enqueue { false }
        executor.notifyWhenIdle(on: .global(qos: .userInitiated)) { succeeded in
            XCTAssertFalse(succeeded)
            completionCalled.fulfill()
        }

        wait(for: [completionCalled], timeout: 1)
    }

    @MainActor
    func testDeleteFailureDoesNotRunDestructiveAppCleanup() {
        let walletId = Data(repeating: 0x22, count: 32)
        var appStateCleared = false

        XCTAssertThrowsError(try SwiftDashSDKWalletWiper.deleteWalletFromSDK(
            walletId,
            deleteWallet: { _ in
                throw WalletLifecycleTestError.walletDeletion
            },
            clearAppState: { _ in
                appStateCleared = true
            },
            scope: "testnet"
        ))

        XCTAssertFalse(appStateCleared)
    }

    func testLegacyCleanupAuthorizationScope() {
        XCTAssertTrue(
            SwiftDashSDKWalletWipeAuthorization.recoveryFlow
                .removesMatchingLegacyMnemonicAccounts)
        XCTAssertFalse(
            SwiftDashSDKWalletWipeAuthorization.recoveryFlow
                .removesAllLegacyMnemonicAccounts)

        XCTAssertTrue(
            SwiftDashSDKWalletWipeAuthorization.confirmedDeleteAll
                .removesAllLegacyMnemonicAccounts)
        XCTAssertFalse(
            SwiftDashSDKWalletWipeAuthorization.confirmedDeleteAll
                .removesMatchingLegacyMnemonicAccounts)

        for authorization in [
            SwiftDashSDKWalletWipeAuthorization.debugReset,
            .screenshotReplacement,
        ] {
            XCTAssertFalse(authorization.removesMatchingLegacyMnemonicAccounts)
            XCTAssertFalse(authorization.removesAllLegacyMnemonicAccounts)
        }
    }
}

final class StoredWalletInventoryTests: XCTestCase {
    private let seedA = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let seedB = "legal winner thank year wave sausage worth useful legal winner thank yellow"

    func testDistinctWalletCountDeduplicatesNetworkScopedCopiesOfOneSeed() {
        let seed = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let entries = [
            (walletId: Data([0x01]), mnemonic: seed),
            (walletId: Data([0x02]), mnemonic: seed),
        ]

        XCTAssertEqual(SwiftDashSDKHost.distinctWalletCount(in: entries), 1)
    }

    func testDistinctWalletCountIncludesDifferentSeedsAcrossNetworks() {
        let entries = [
            (
                walletId: Data([0x01]),
                mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"),
            (
                walletId: Data([0x02]),
                mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow"),
        ]

        XCTAssertEqual(SwiftDashSDKHost.distinctWalletCount(in: entries), 2)
    }

    func testRecoveryFiltersPersistedWalletsByNetwork() throws {
        let idsA = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedA)
        let idsB = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedB)
        let mainnetId = try XCTUnwrap(idsA[.mainnet])
        let testnetId = try XCTUnwrap(idsB[.testnet])
        let entries = [
            (walletId: mainnetId, mnemonic: seedA),
            (walletId: testnetId, mnemonic: seedB),
        ]

        let mainnet = SwiftDashSDKHost.recoverablePersistedMnemonics(
            entries,
            for: .mainnet)
        let testnet = SwiftDashSDKHost.recoverablePersistedMnemonics(
            entries,
            for: .testnet)

        XCTAssertEqual(mainnet.map { $0.walletId }, [mainnetId])
        XCTAssertEqual(testnet.map { $0.walletId }, [testnetId])
    }

    func testRecoverySkipsUnrecognizedStoredId() {
        let entries = [
            (walletId: Data(repeating: 0xff, count: 32), mnemonic: seedA),
        ]

        XCTAssertTrue(SwiftDashSDKHost.recoverablePersistedMnemonics(
            entries,
            for: .mainnet).isEmpty)
        XCTAssertTrue(SwiftDashSDKHost.recoverablePersistedMnemonics(
            entries,
            for: .testnet).isEmpty)
    }

    func testMirroredSeedClassifiesAsTwoStoredNetworks() throws {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedA)
        let mainnetId = try XCTUnwrap(ids[.mainnet])
        let testnetId = try XCTUnwrap(ids[.testnet])
        let entries = [
            (walletId: mainnetId, mnemonic: seedA),
            (walletId: testnetId, mnemonic: seedA),
        ]

        XCTAssertEqual(
            try SwiftDashSDKHost.persistedSDKWalletNetworks(in: entries),
            Set([.mainnet, .testnet]))
    }

    func testLogicalWalletIdsAreNetworkScoped() throws {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedA)

        XCTAssertEqual(
            ids.count,
            SwiftDashSDKStoredWalletNetworkResolver.storableNetworks.count)
        // All ids distinct, not just mainnet vs testnet: a collision
        // would make one network's deletion remove another network's wallet.
        let distinctIds = Set(ids.values)
        XCTAssertEqual(distinctIds.count, ids.count)
    }

    // MARK: - Devnet configuration

    /// The wipe enumerates devnet stores by directory name, and the bare
    /// `devnet` scope counts: naming stores after the configured devnet is
    /// newer than devnet support, so a device that used devnet before it — or
    /// with no name configured — keeps its wallet and identity rows there. A
    /// wipe that skipped that scope would remove the shared mnemonic while
    /// those rows survive, leaving records nothing can enumerate afterwards.
    func testDevnetScopeDirectoriesIncludeTheBareScope() {
        XCTAssertTrue(Network.devnet.ownsScopeDirectory("devnet"))
        XCTAssertTrue(Network.devnet.ownsScopeDirectory("devnet-moutai"))
    }

    /// Mainnet and testnet stores sit in the same parent directory and must
    /// never be opened — or deleted — as devnet scopes.
    func testDevnetScopeDirectoriesExcludeOtherNetworks() {
        XCTAssertFalse(Network.devnet.ownsScopeDirectory("mainnet"))
        XCTAssertFalse(Network.devnet.ownsScopeDirectory("testnet"))
        XCTAssertFalse(Network.devnet.ownsScopeDirectory("devnetmoutai"))
    }

    /// The local network keeps a store per chain label, and neither side may
    /// open or delete the other's.
    func testLocalScopeDirectoriesAreItsOwn() {
        XCTAssertTrue(Network.regtest.ownsScopeDirectory("regtest"))
        XCTAssertTrue(Network.regtest.ownsScopeDirectory("regtest-local"))
        for other in ["mainnet", "testnet", "devnet", "devnet-moutai", "regtestlocal"] {
            XCTAssertFalse(Network.regtest.ownsScopeDirectory(other), other)
        }
        XCTAssertFalse(Network.devnet.ownsScopeDirectory("regtest-local"))
        XCTAssertFalse(Network.mainnet.ownsScopeDirectory("mainnet-local"))
    }

    func testDevnetNameRejectsWhitespaceAndSlash() {
        // Mirrors `platform_wallet_manager_spv_start`, which rejects both —
        // after the runtime has already been torn down, hence the pre-check.
        XCTAssertNotNil(DevnetConfiguration.devnetNameValidationError("mou tai"))
        XCTAssertNotNil(DevnetConfiguration.devnetNameValidationError(" moutai"))
        XCTAssertNotNil(DevnetConfiguration.devnetNameValidationError("moutai "))
        XCTAssertNotNil(DevnetConfiguration.devnetNameValidationError("a/b"))
    }

    func testDevnetNameAcceptsAPlainNameAndDeliberateClearing() {
        XCTAssertNil(DevnetConfiguration.devnetNameValidationError("moutai"))
        // Empty is not an error: clearing the field is how devnet is
        // deliberately unconfigured.
        XCTAssertNil(DevnetConfiguration.devnetNameValidationError(""))
    }

    func testDevnetProvisionsOnlyItself() throws {
        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [],
                currentNetwork: .devnet),
            [.devnet])
    }

    func testMainnetProvisioningNeverMirrorsToDevnet() throws {
        // Devnet exists only in internal builds, and a devnet wallet row is
        // useless without devnet coordinates — creating one as a side effect
        // of onboarding on mainnet would also demand a devnet SDK.
        XCTAssertFalse(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [],
                currentNetwork: .mainnet)
                .contains(.devnet))
    }

    func testDevnetProvisioningSkipsAnAlreadyStoredDevnetWallet() throws {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedA)
        let devnetId = try XCTUnwrap(ids[.devnet])

        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [devnetId],
                currentNetwork: .devnet),
            [])
    }

    func testAddWalletCreatesCurrentNetworkThenMissingMirror() throws {
        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [],
                currentNetwork: .mainnet),
            [.mainnet, .testnet])
        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [],
                currentNetwork: .testnet),
            [.testnet, .mainnet])
    }

    func testAddWalletCreatesOnlyMissingNetworkMirror() throws {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: seedA)
        let mainnetId = try XCTUnwrap(ids[.mainnet])
        let testnetId = try XCTUnwrap(ids[.testnet])

        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [mainnetId],
                currentNetwork: .mainnet),
            [.testnet])
        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: seedA,
                persistedWalletIds: [mainnetId, testnetId],
                currentNetwork: .mainnet),
            [])
    }

    func testRecoveryWipeTreatsMirroredIdsAsOneNormalizedSeed() {
        XCTAssertEqual(
            SwiftDashSDKWalletWiper.soleNormalizedMnemonic(
                in: [seedA, "  \(seedA.uppercased())  "]),
            seedA)
    }

    func testRecoveryWipeRejectsEmptyOrDifferentSeeds() {
        XCTAssertNil(SwiftDashSDKWalletWiper.soleNormalizedMnemonic(in: []))
        XCTAssertNil(
            SwiftDashSDKWalletWiper.soleNormalizedMnemonic(
                in: [seedA, seedB]))
    }
}

final class LegacyMnemonicSelectionTests: XCTestCase {
    func testTargetedCleanupSelectsOnlyMatchingNormalizedSeed() {
        let target = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let other = "legal winner thank year wave sausage worth useful legal winner thank yellow"
        let entries = [
            SwiftDashSDKKeyMigrator.LegacyMnemonicEntry(
                account: "WALLET_MNEMONIC_KEY_a",
                mnemonic: "  \(target.uppercased())  "),
            SwiftDashSDKKeyMigrator.LegacyMnemonicEntry(
                account: "WALLET_MNEMONIC_KEY_b",
                mnemonic: other),
        ]

        XCTAssertEqual(
            SwiftDashSDKKeyMigrator.legacyMnemonicAccountsToRemove(
                matching: target,
                in: entries),
            ["WALLET_MNEMONIC_KEY_a"])
    }
}

final class WipeAcceptancePhraseTests: XCTestCase {
    private let polishPhrase =
        "Akceptuję to, że stracę wszystkie moje monety jeśli nie będę miał frazy do odzyskiwania portfela"

    func testRawPrecomposedPhraseMatchesDecomposedUnicodeWithoutRemovingPunctuation() {
        let decomposed = polishPhrase.decomposedStringWithCompatibilityMapping

        XCTAssertTrue(DWRecoverModel.wipeAcceptancePhraseMatches(
            polishPhrase,
            expectedPhrase: decomposed))
    }

    func testCaseAndWhitespaceAreNormalized() {
        let typed =
            "  AKCEPTUJĘ   TO, ŻE  STRACĘ WSZYSTKIE MOJE MONETY JEŚLI NIE BĘDĘ MIAŁ FRAZY DO ODZYSKIWANIA PORTFELA  "

        XCTAssertTrue(DWRecoverModel.wipeAcceptancePhraseMatches(
            typed,
            expectedPhrase: polishPhrase))
    }

    func testSemanticChangesAreRejected() {
        let missingDiacritic = polishPhrase.replacingOccurrences(
            of: "Akceptuję",
            with: "Akceptuje")
        let missingComma = polishPhrase.replacingOccurrences(
            of: "to, że",
            with: "to że")
        let changedWord = polishPhrase.replacingOccurrences(
            of: "monety",
            with: "środki")

        XCTAssertFalse(DWRecoverModel.wipeAcceptancePhraseMatches(
            missingDiacritic,
            expectedPhrase: polishPhrase))
        XCTAssertFalse(DWRecoverModel.wipeAcceptancePhraseMatches(
            missingComma,
            expectedPhrase: polishPhrase))
        XCTAssertFalse(DWRecoverModel.wipeAcceptancePhraseMatches(
            changedWord,
            expectedPhrase: polishPhrase))
    }

    func testAcceptanceTextCanMatchBelowMnemonicWordThreshold() {
        let phrase = "確認"

        XCTAssertLessThan((phrase as NSString).wordsCount, 10)
        XCTAssertTrue(DWRecoverModel.wipeAcceptancePhraseMatches(
            phrase,
            expectedPhrase: phrase))
    }

    func testObjectiveCBridgeAcceptsPhraseOnlyInSupportWipeMode() {
        let supportModel = DWRecoverModel(action: .supportWipe)
        let regularWipeModel = DWRecoverModel(action: .wipe)
        let resetPinModel = DWRecoverModel(action: .resetPin)
        let localizedPhrase = supportModel.wipeAcceptPhrase()

        XCTAssertTrue(supportModel.isWipeAcceptancePhrase(localizedPhrase))
        XCTAssertFalse(regularWipeModel.isWipeAcceptancePhrase(localizedPhrase))
        XCTAssertFalse(resetPinModel.isWipeAcceptancePhrase(localizedPhrase))
        XCTAssertFalse(supportModel.isWipeAcceptancePhrase("wipe"))
        XCTAssertFalse(supportModel.isWipeAcceptancePhrase("exterminate!"))
    }
}

final class RecoveryPhraseRoutingTests: XCTestCase {
    private enum EntryReadError: Error {
        case unreadable
        case invalidMnemonic
    }

    private let seedA = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    private let seedB = "legal winner thank year wave sausage worth useful legal winner thank yellow"

    func testUnreadableNeighborDoesNotHideReadableWallet() throws {
        let walletA = Data(repeating: 0x01, count: 32)
        let walletB = Data(repeating: 0x02, count: 32)
        let result = try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [walletA, walletB],
            loadEntry: { walletId in
                guard walletId == walletA else { throw EntryReadError.unreadable }
                return self.entry(
                    walletId: walletA,
                    canonicalId: walletA,
                    mnemonic: self.seedA,
                    network: .mainnet)
            })

        XCTAssertEqual(result.entries.map(\.walletId), [walletA])
        XCTAssertEqual(result.skippedWalletIds, [walletB])
        XCTAssertEqual(result.skippedErrors.count, 1)
    }

    func testInvalidNeighborDoesNotHideTwoReadableWallets() throws {
        let walletA = Data(repeating: 0x11, count: 32)
        let walletB = Data(repeating: 0x12, count: 32)
        let walletC = Data(repeating: 0x13, count: 32)
        let result = try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [walletA, walletB, walletC],
            loadEntry: { walletId in
                switch walletId {
                case walletA:
                    return self.entry(
                        walletId: walletA,
                        canonicalId: walletA,
                        mnemonic: self.seedA,
                        network: .mainnet)
                case walletB:
                    return self.entry(
                        walletId: walletB,
                        canonicalId: walletB,
                        mnemonic: self.seedB,
                        network: .testnet)
                default:
                    throw EntryReadError.invalidMnemonic
                }
            })
        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: result.entries,
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [walletA: "A", walletB: "B"])

        guard case .choose(let options) = RecoveryPhraseInventory.route(for: descriptors) else {
            return XCTFail("Expected readable wallets to remain in the chooser")
        }
        XCTAssertEqual(options.map(\.displayName), ["A", "B"])
        XCTAssertEqual(result.skippedWalletIds, [walletC])
    }

    func testOnlyUnreadableEntriesProduceReadFailure() {
        let walletA = Data(repeating: 0x21, count: 32)
        XCTAssertThrowsError(try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [walletA],
            loadEntry: { _ in throw EntryReadError.unreadable }
        )) { error in
            guard case RecoveryPhraseInventoryError.noReadableRecoveryPhrase = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testNoStoredWalletIdsRemainAvailableAsEmptyInventory() throws {
        let result = try RecoveryPhraseInventory.collectReadableEntries(
            walletIds: [],
            loadEntry: { _ in throw EntryReadError.unreadable })

        XCTAssertTrue(result.entries.isEmpty)
        XCTAssertTrue(result.skippedWalletIds.isEmpty)
    }

    func testSingleWalletRoutesDirectly() throws {
        let walletId = Data(repeating: 0x01, count: 32)
        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: [entry(walletId: walletId, canonicalId: walletId, mnemonic: seedA, network: .mainnet)],
            currentNetwork: .mainnet,
            activeWalletIds: [.mainnet: walletId],
            displayNames: [walletId: "Primary"])

        guard case .direct(let descriptor) = RecoveryPhraseInventory.route(for: descriptors) else {
            return XCTFail("Expected one logical wallet to route directly")
        }
        XCTAssertEqual(descriptor.sourceWalletId, walletId)
        XCTAssertEqual(descriptor.displayName, "Primary")
    }

    func testMirroredNetworkEntriesForSameSeedRouteDirectly() throws {
        let mainnetId = Data(repeating: 0x11, count: 32)
        let testnetId = Data(repeating: 0x22, count: 32)
        let entries = [
            entry(walletId: mainnetId, canonicalId: mainnetId, mnemonic: seedA, network: .mainnet),
            entry(walletId: testnetId, canonicalId: mainnetId, mnemonic: seedA, network: .testnet),
        ]
        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: entries,
            currentNetwork: .testnet,
            activeWalletIds: [.testnet: testnetId],
            displayNames: [testnetId: "Mirrored"])

        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].sourceWalletId, testnetId)
        XCTAssertEqual(descriptors[0].networks, [.mainnet, .testnet])
        guard case .direct = RecoveryPhraseInventory.route(for: descriptors) else {
            return XCTFail("A mirrored seed must not show a chooser")
        }
    }

    func testDistinctSeedsRouteToChooser() throws {
        let walletA = Data(repeating: 0x31, count: 32)
        let walletB = Data(repeating: 0x42, count: 32)
        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: [
                entry(walletId: walletA, canonicalId: walletA, mnemonic: seedA, network: .mainnet),
                entry(walletId: walletB, canonicalId: walletB, mnemonic: seedB, network: .testnet),
            ],
            currentNetwork: .mainnet,
            activeWalletIds: [.mainnet: walletA],
            displayNames: [walletA: "A", walletB: "B"])

        guard case .choose(let options) = RecoveryPhraseInventory.route(for: descriptors) else {
            return XCTFail("Distinct seeds must show the wallet chooser")
        }
        XCTAssertEqual(options.map(\.displayName), ["A", "B"])
        XCTAssertEqual(options.map(\.sourceWalletId), [walletA, walletB])
    }

    func testEmptyInventoryIsUnavailable() {
        XCTAssertEqual(RecoveryPhraseInventory.route(for: []), .unavailable)
    }

    func testConflictingMnemonicForCanonicalWalletFailsClosed() {
        let canonicalId = Data(repeating: 0x51, count: 32)
        XCTAssertThrowsError(try RecoveryPhraseInventory.makeDescriptors(
            entries: [
                entry(walletId: canonicalId, canonicalId: canonicalId, mnemonic: seedA, network: .mainnet),
                entry(
                    walletId: Data(repeating: 0x52, count: 32),
                    canonicalId: canonicalId,
                    mnemonic: seedB,
                    network: .testnet),
            ],
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [:]))
    }

    /// A build without `DASH_DEVNET` must not surface devnet material here.
    /// Enumeration classifies by derived wallet id, independent of what the
    /// build can select, so a mirrored devnet entry would otherwise label the
    /// row `Mainnet, Devnet`.
    func testDevnetEntriesAreDroppedWhenTheBuildCannotSelectDevnet() throws {
        let mainnetId = Data(repeating: 0x31, count: 32)
        let devnetId = Data(repeating: 0x32, count: 32)
        let entries = [
            entry(walletId: mainnetId, canonicalId: mainnetId, mnemonic: seedA, network: .mainnet),
            entry(walletId: devnetId, canonicalId: mainnetId, mnemonic: seedA, network: .devnet),
        ]

        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: RecoveryPhraseInventory.selectableEntries(entries, devnetAvailable: false),
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [mainnetId: "Primary"])

        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].networks, [.mainnet])
        XCTAssertEqual(descriptors[0].sourceWalletId, mainnetId)
    }

    /// A devnet-only phrase gets a descriptor of its own — a revealable row
    /// for material `hasWallet` deliberately hides. It must not reach the
    /// chooser in a shipping build.
    func testDevnetOnlyPhraseLeavesTheChooserWhenDevnetIsUnavailable() throws {
        let mainnetId = Data(repeating: 0x41, count: 32)
        let devnetId = Data(repeating: 0x42, count: 32)
        let entries = [
            entry(walletId: mainnetId, canonicalId: mainnetId, mnemonic: seedA, network: .mainnet),
            entry(walletId: devnetId, canonicalId: devnetId, mnemonic: seedB, network: .devnet),
        ]

        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: RecoveryPhraseInventory.selectableEntries(entries, devnetAvailable: false),
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [mainnetId: "Primary", devnetId: "Devnet wallet"])

        guard case .direct(let descriptor) = RecoveryPhraseInventory.route(for: descriptors) else {
            return XCTFail("Expected only the selectable wallet to remain")
        }
        XCTAssertEqual(descriptor.sourceWalletId, mainnetId)
    }

    /// An inventory that is entirely devnet reads as "no recovery phrase"
    /// rather than offering a phrase the build cannot act on.
    func testAnEntirelyDevnetInventoryIsUnavailableWhenDevnetIsUnavailable() throws {
        let devnetId = Data(repeating: 0x61, count: 32)
        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: RecoveryPhraseInventory.selectableEntries(
                [entry(walletId: devnetId, canonicalId: devnetId, mnemonic: seedA, network: .devnet)],
                devnetAvailable: false),
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [:])

        XCTAssertTrue(descriptors.isEmpty)
        XCTAssertEqual(RecoveryPhraseInventory.route(for: descriptors), .unavailable)
    }

    /// The gate is conditional, not a removal: an internal build still lists
    /// every network it can select.
    func testDevnetEntriesSurviveWhenTheBuildOffersDevnet() throws {
        let mainnetId = Data(repeating: 0x51, count: 32)
        let devnetId = Data(repeating: 0x52, count: 32)
        let entries = [
            entry(walletId: mainnetId, canonicalId: mainnetId, mnemonic: seedA, network: .mainnet),
            entry(walletId: devnetId, canonicalId: mainnetId, mnemonic: seedA, network: .devnet),
        ]

        let selectable = RecoveryPhraseInventory.selectableEntries(entries, devnetAvailable: true)
        XCTAssertEqual(selectable.count, 2)

        let descriptors = try RecoveryPhraseInventory.makeDescriptors(
            entries: selectable,
            currentNetwork: .mainnet,
            activeWalletIds: [:],
            displayNames: [mainnetId: "Primary"])

        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].networks, [.mainnet, .devnet])
    }

    /// Local material follows its own availability, not devnet's: a build for
    /// the team can offer devnet and never offers the local network.
    func testLocalEntriesFollowTheirOwnAvailability() {
        let devnetId = Data(repeating: 0x71, count: 32)
        let localId = Data(repeating: 0x72, count: 32)
        let entries = [
            entry(walletId: devnetId, canonicalId: devnetId, mnemonic: seedA, network: .devnet),
            entry(walletId: localId, canonicalId: devnetId, mnemonic: seedA, network: .local),
        ]

        XCTAssertEqual(
            RecoveryPhraseInventory.selectableEntries(entries, devnetAvailable: true, localAvailable: false)
                .map(\.walletId), [devnetId])
        XCTAssertEqual(
            RecoveryPhraseInventory.selectableEntries(entries, devnetAvailable: true, localAvailable: true)
                .map(\.walletId), [devnetId, localId])
    }

    private func entry(
        walletId: Data,
        canonicalId: Data,
        mnemonic: String,
        network: RecoveryPhraseWalletNetwork
    ) -> RecoveryPhraseInventoryEntry {
        RecoveryPhraseInventoryEntry(
            walletId: walletId,
            canonicalWalletId: canonicalId,
            normalizedMnemonic: mnemonic,
            network: network)
    }
}

final class MnemonicFirstWalletCreationTests: XCTestCase {
    func testPersistenceFailureDoesNotCreateWallet() async {
        var storedMnemonic: String?
        var createCalled = false

        do {
            _ = try await MnemonicFirstWalletCreation.run(
                mnemonic: "test mnemonic",
                persistMnemonic: {
                    storedMnemonic = "partially written"
                    throw WalletLifecycleTestError.mnemonicPersistence
                },
                retrieveMnemonic: {
                    storedMnemonic ?? ""
                },
                rollbackMnemonic: {
                    storedMnemonic = nil
                },
                createWallet: {
                    createCalled = true
                    return 1
                })
            XCTFail("expected mnemonicPersistence")
        } catch {
            guard case MnemonicFirstWalletCreationError.mnemonicPersistence = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertFalse(createCalled)
        XCTAssertNil(storedMnemonic)
    }

    func testMnemonicIsAvailableBeforeWalletCreation() async throws {
        let mnemonic = "test mnemonic"
        var storedMnemonic: String?

        let wallet = try await MnemonicFirstWalletCreation.run(
            mnemonic: mnemonic,
            persistMnemonic: {
                storedMnemonic = mnemonic
            },
            retrieveMnemonic: {
                storedMnemonic ?? ""
            },
            rollbackMnemonic: {
                storedMnemonic = nil
            },
            createWallet: {
                XCTAssertEqual(storedMnemonic, mnemonic)
                return 7
            })

        XCTAssertEqual(wallet, 7)
        XCTAssertEqual(storedMnemonic, mnemonic)
    }

    func testCreationFailureRemovesProvisionalMnemonicAndPropagatesError() async {
        let mnemonic = "test mnemonic"
        var storedMnemonic: String?

        do {
            _ = try await MnemonicFirstWalletCreation.run(
                mnemonic: mnemonic,
                persistMnemonic: {
                    storedMnemonic = mnemonic
                },
                retrieveMnemonic: {
                    storedMnemonic ?? ""
                },
                rollbackMnemonic: {
                    storedMnemonic = nil
                },
                createWallet: { () async throws -> Int in
                    throw WalletLifecycleTestError.walletCreation
                })
            XCTFail("expected walletCreation")
        } catch {
            guard case MnemonicFirstWalletCreationError.walletCreation = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertNil(storedMnemonic)
    }

    /// The rollback must also run when the failure happens AFTER the async
    /// create closure suspended (the off-main SDK create) — same transaction
    /// semantics as the old synchronous closure.
    func testCreationFailureAfterSuspensionRestoresPreviousMnemonic() async {
        let previousMnemonic = "previous mnemonic"
        let replacementMnemonic = "replacement mnemonic"
        var storedMnemonic: String? = previousMnemonic

        do {
            _ = try await MnemonicFirstWalletCreation.run(
                mnemonic: replacementMnemonic,
                persistMnemonic: {
                    storedMnemonic = replacementMnemonic
                },
                retrieveMnemonic: {
                    storedMnemonic ?? ""
                },
                rollbackMnemonic: {
                    storedMnemonic = previousMnemonic
                },
                createWallet: { () async throws -> Int in
                    await Task.yield()
                    throw WalletLifecycleTestError.walletCreation
                })
            XCTFail("expected walletCreation")
        } catch {
            guard case MnemonicFirstWalletCreationError.walletCreation = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertEqual(storedMnemonic, previousMnemonic)
    }
}

// MARK: - Devnet provisioning source

/// First devnet entry must provision the wallet the user entered devnet from,
/// or nothing — never another stored seed in its place.
final class DevnetProvisioningSourceTests: XCTestCase {
    private enum KeychainTestError: Error { case unreadable }

    private let sourceId = Data(repeating: 0xA1, count: 32)
    private let otherId = Data(repeating: 0xB2, count: 32)
    private let validPhrase =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    func testNoRecordedSourceIsNotRecorded() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: nil,
            storedWalletIds: { XCTFail("no Keychain read without a source"); return [] },
            readMnemonic: { _ in XCTFail("no Keychain read without a source"); return "" })

        XCTAssertEqual(source, .notRecorded)
    }

    func testReadableValidSourceYieldsItsPhrase() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: sourceId,
            storedWalletIds: { [self.otherId, self.sourceId] },
            readMnemonic: { id in
                XCTAssertEqual(id, self.sourceId)
                return self.validPhrase
            })

        XCTAssertEqual(source, .phrase(validPhrase))
    }

    func testSourceAbsentFromACompleteReadIsDeleted() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: sourceId,
            storedWalletIds: { [self.otherId] },
            readMnemonic: { _ in XCTFail("a deleted source has nothing to read"); return "" })

        XCTAssertEqual(source, .deleted)
    }

    func testEnumerationFailureIsUnavailableNotNotRecorded() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: sourceId,
            storedWalletIds: { throw KeychainTestError.unreadable },
            readMnemonic: { _ in "" })

        guard case .unavailable = source else {
            return XCTFail("expected unavailable, got \(source)")
        }
    }

    func testUnreadableSourceMnemonicIsUnavailable() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: sourceId,
            storedWalletIds: { [self.sourceId, self.otherId] },
            readMnemonic: { _ in throw KeychainTestError.unreadable })

        guard case .unavailable = source else {
            return XCTFail("expected unavailable, got \(source)")
        }
    }

    func testInvalidOrEmptySourceMnemonicIsUnavailable() {
        for stored in ["", "not a valid mnemonic phrase at all"] {
            let source = SwiftDashSDKHost.resolveProvisioningSource(
                sourceWalletId: sourceId,
                storedWalletIds: { [self.sourceId] },
                readMnemonic: { _ in stored })

            guard case .unavailable = source else {
                return XCTFail("expected unavailable for \(stored.debugDescription), got \(source)")
            }
        }
    }

    func testAnUnreadableUnrelatedWalletDoesNotBlockTheSource() {
        let source = SwiftDashSDKHost.resolveProvisioningSource(
            sourceWalletId: sourceId,
            storedWalletIds: { [self.otherId, self.sourceId] },
            readMnemonic: { id in
                guard id == self.sourceId else { throw KeychainTestError.unreadable }
                return self.validPhrase
            })

        XCTAssertEqual(source, .phrase(validPhrase))
    }
}
