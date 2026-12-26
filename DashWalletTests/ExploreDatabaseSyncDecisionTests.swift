//
//  ExploreDatabaseSyncDecisionTests.swift
//  DashWalletTests
//

@testable import dashpay
import SQLite
import XCTest

/// The installed explore.db is replaced whenever it does not come from the archive this app reads
/// now: the other network's archive, an older archive version (v4), or no recorded archive at all.
/// Only a file from the current archive is compared by version.
final class ExploreDatabaseSyncDecisionTests: XCTestCase {
    private let mainnet = ExploreDatabaseSyncManager.archiveName(network: "mainnet")
    private let testnet = ExploreDatabaseSyncManager.archiveName(network: "testnet")

    func testEachNetworkReadsItsV5Archive() {
        XCTAssertEqual(mainnet, "explore-v5.db")
        XCTAssertEqual(testnet, "explore-v5-testnet.db")
    }

    func testAMissingFileIsDownloadedWhateverTheSavedVersion() {
        XCTAssertEqual(decision(exists: false, installed: testnet, server: 1, installedVersion: 100),
                       .downloadMissingFile)
    }

    func testAnInstalledV4FileIsReplacedEvenWithTheSameOrAnOlderTimestamp() {
        for v4 in ["explore-v4-testnet.db", "explore-v4.db"] {
            XCTAssertEqual(decision(installed: v4, server: 100, installedVersion: 100), .downloadOtherArchive)
            XCTAssertEqual(decision(installed: v4, server: 50, installedVersion: 100), .downloadOtherArchive)
        }
    }

    func testAnUpgradeWithNoRecordedArchiveIsReplaced() {
        // Builds before v5 recorded only the network ("testnet"), under another key.
        XCTAssertEqual(decision(installed: nil, server: 100, installedVersion: 100), .downloadOtherArchive)
        XCTAssertEqual(decision(installed: "testnet", server: 100, installedVersion: 100), .downloadOtherArchive)
    }

    // MARK: - The installed archive is known only while no other build wrote the file

    private typealias Versions = ExploreDatabaseSyncManager.VersionKeyValues

    private let installed = Versions(mainnet: 1_797_444_711.585, testnet: 1_797_368_715.405, unsuffixed: 0)

    private func known(stored: String?, legacy: String? = nil, now versions: Versions) -> String? {
        ExploreDatabaseSyncManager.installedArchive(stored: stored, legacyNetwork: legacy, versions: versions)
    }

    private var stamp: String {
        ExploreDatabaseSyncManager.archiveStamp(archive: mainnet, versions: installed)
    }

    func testTheArchiveThisBuildInstalledIsKnownWhileNothingElseWroteTheFile() {
        XCTAssertEqual(known(stored: stamp, now: installed), mainnet)
    }

    func testNoStampOrAnUnstampedMarkerIsUnknown() {
        XCTAssertNil(known(stored: nil, now: installed))
        XCTAssertNil(known(stored: mainnet, now: installed))
    }

    func testABuildWithTheNetworkMarkerWritingTheFileMakesItUnknown() {
        // A 9.0 build re-downloads its v4 with the value its key already holds: only its marker tells.
        XCTAssertNil(known(stored: stamp, legacy: "mainnet", now: installed))
    }

    func testAnOlderBuildDownloadingOnTheSameNetworkMakesItUnknown() {
        // v5, then 8.6.0 downloads a newer mainnet v4 (it writes no marker), then this build.
        let after = Versions(mainnet: 1_797_569_428.09, testnet: installed.testnet, unsuffixed: 0)
        XCTAssertNil(known(stored: stamp, now: after))
    }

    func testAnOlderBuildDownloadingOnTheOtherNetworkMakesItUnknown() {
        let after = Versions(mainnet: installed.mainnet, testnet: 1_796_604_759.493, unsuffixed: 0)
        XCTAssertNil(known(stored: stamp, now: after))
    }

    func testABuildBefore842WritingTheUnsuffixedKeyMakesItUnknown() {
        let after = Versions(mainnet: installed.mainnet, testnet: installed.testnet, unsuffixed: 1_689_686_772.332)
        XCTAssertNil(known(stored: stamp, now: after))
    }

    func testABundledCopyMakesItUnknown() {
        let after = Versions(mainnet: bundleExploreDatabaseSyncTime, testnet: installed.testnet, unsuffixed: 0)
        XCTAssertNil(known(stored: stamp, now: after))
    }

    func testTheOtherNetworksFileIsReplacedEvenWhenItsVersionIsNewer() {
        XCTAssertEqual(decision(installed: mainnet, server: 50, installedVersion: 100), .downloadOtherArchive)
    }

    func testTheCurrentArchiveIsComparedByVersion() {
        XCTAssertEqual(decision(installed: testnet, server: 101, installedVersion: 100), .downloadNewerVersion)
        XCTAssertEqual(decision(installed: testnet, server: 100, installedVersion: 100), .upToDate)
        XCTAssertEqual(decision(installed: testnet, server: 99, installedVersion: 100), .upToDate)
    }

    // MARK: An install that finishes late

    func testAnOlderCompletionOfTheInstalledArchiveIsStale() {
        XCTAssertTrue(isStale(readable: true, installed: testnet, version: 100, installedVersion: 101))
        XCTAssertTrue(isStale(readable: true, installed: testnet, version: 100, installedVersion: 100))
    }

    func testANewerCompletionOrAnotherArchiveIsNotStale() {
        XCTAssertFalse(isStale(readable: true, installed: testnet, version: 101, installedVersion: 100))
        XCTAssertFalse(isStale(readable: true, installed: mainnet, version: 100, installedVersion: 101))
        XCTAssertFalse(isStale(readable: true, installed: nil, version: 100, installedVersion: 101))
    }

    /// `syncDecision` asks for a download when the file is gone whatever the saved version says, so that
    /// download must be installed, even at the saved version.
    func testACompletionIsNeverStaleWhileTheFileIsMissingOrUnreadable() {
        XCTAssertEqual(decision(exists: false, installed: testnet, server: 100, installedVersion: 100), .downloadMissingFile)
        XCTAssertFalse(isStale(readable: false, installed: testnet, version: 100, installedVersion: 100))
    }

    private func isStale(readable: Bool, installed: String?, version: TimeInterval,
                         installedVersion: TimeInterval) -> Bool {
        ExploreDatabaseSyncManager.isStaleCompletion(localDatabaseIsReadable: readable, installedArchive: installed,
                                                     archive: testnet, version: version, installedVersion: installedVersion)
    }

    // MARK: A file the app can read

    func testAFileWithTextMerchantIdsAndTheEnabledMarkIsCurrent() throws {
        let url = try makeDatabase(merchantIdType: "TEXT", providerColumns: "merchantId TEXT, provider TEXT, savingsPercentage INTEGER, denominationsType TEXT, sourceId TEXT, active INTEGER")
        XCTAssertFalse(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileWithIntegerMerchantIdsIsOutdated() throws {
        let url = try makeDatabase(merchantIdType: "INTEGER", providerColumns: "merchantId INTEGER, provider TEXT, savingsPercentage INTEGER, denominationsType TEXT, sourceId TEXT, active INTEGER")
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileWhoseProvidersHaveNoEnabledMarkIsOutdated() throws {
        let url = try makeDatabase(merchantIdType: "TEXT", providerColumns: "merchantId TEXT, provider TEXT")
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileMissingAnyColumnTheDAOReadsIsOutdated() throws {
        let url = try makeDatabase(merchantIdType: "TEXT", providerColumns: "merchantId TEXT, active INTEGER")
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testColumnNamesAreReadCaseInsensitively() throws {
        let url = try makeDatabase(merchantIdType: "TEXT", providerColumns:
            "MERCHANTID TEXT, Provider TEXT, SavingsPercentage INTEGER, DenominationsType TEXT, SourceId TEXT, ACTIVE INTEGER")
        XCTAssertFalse(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileWithoutTheProviderRowsTableIsOutdated() throws {
        let url = try makeDatabase(merchantIdType: "TEXT", providerColumns: nil)
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileWithoutTheMerchantTableIsOutdated() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("explore-\(UUID().uuidString).db")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try Connection(url.path).execute("CREATE TABLE other (a TEXT)")
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    func testAFileThatCannotBeReadIsOutdated() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("explore-\(UUID().uuidString).db")
        try Data(repeating: 0x41, count: 4096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(ExploreDatabaseConnection.hasOutdatedSchema(at: url))
    }

    private func makeDatabase(merchantIdType: String, providerColumns: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("explore-\(UUID().uuidString).db")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let db = try Connection(url.path)
        try db.execute("CREATE TABLE merchant (merchantId \(merchantIdType) NOT NULL, name TEXT)")
        if let providerColumns {
            try db.execute("CREATE TABLE gift_card_providers (\(providerColumns))")
        }
        return url
    }

    // MARK: Letting go of the file

    /// `commitInstall` swaps the file right after posting databaseWillBeUpdatedNotification on the main
    /// thread, so the connection must have let go by the time the post returns.
    @MainActor
    func testTheConnectionLetsGoBeforeThePostOfTheWillUpdateNotificationReturns() throws {
        let connection = ExploreDatabaseConnection()
        connection.db = try Connection(.inMemory)

        NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification, object: nil)

        XCTAssertNil(connection.db)
    }

    private func decision(exists: Bool = true, installed: String?, server: TimeInterval,
                          installedVersion: TimeInterval) -> ExploreDatabaseSyncManager.SyncDecision {
        ExploreDatabaseSyncManager.syncDecision(localDatabaseExists: exists, installedArchive: installed,
                                                archive: testnet, serverVersion: server,
                                                installedVersion: installedVersion)
    }
}
