//
//  ExploreDatabaseCommitInstallTests.swift
//  DashWalletTests
//

@testable import dashpay
import XCTest

/// The step that puts an unzipped archive in place of `explore.db` and records it. It runs on the main
/// thread in one piece, so a refusal leaves the live file, the marker and the connections as they were,
/// and a failure inside it leaves an "unknown archive" marker that downloads again.
@MainActor
final class ExploreDatabaseCommitInstallTests: XCTestCase {
    private var folder: URL!
    private var manager: ExploreDatabaseSyncManager!
    private var live: URL { folder.appendingPathComponent(kExploreDashDatabaseName) }
    private var network: String { manager.currentNetworkName }
    private var archive: String { ExploreDatabaseSyncManager.archiveName(network: network) }

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: NotificationCenter!

    // The manager gets its own folder, defaults and notification center, so the test never touches the
    // app's `explore.db`, its UserDefaults or the connections that listen on the default center.
    override func setUp() {
        super.setUp()
        suiteName = "commit-install-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        center = NotificationCenter()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("commit-install-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        manager = ExploreDatabaseSyncManager(documentsDirectory: folder, defaults: defaults, notificationCenter: center)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func staged(_ content: String) throws -> URL {
        let dir = folder.appendingPathComponent("staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(kExploreDashDatabaseName)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }

    private func commit(_ url: URL, network override: String? = nil) -> Bool {
        let net = override ?? network
        return manager.commitInstall(staged: url, network: net, archive: ExploreDatabaseSyncManager.archiveName(network: net),
                                     version: 500, syncTimestamp: 700)
    }

    // MARK: - The install step

    func testTheStagedFileReplacesTheLiveOneAndTheVersionAndMarkerAreRecorded() throws {
        try "old".write(to: live, atomically: true, encoding: .utf8)

        XCTAssertTrue(commit(try staged("new")))

        XCTAssertEqual(text(live), "new")
        XCTAssertEqual(manager.exploreDatabaseLastVersion, 500)
        XCTAssertEqual(manager.exploreDatabaseLastSyncTimestamp, 700)
        XCTAssertEqual(manager.installedDatabaseArchive, archive)

        // Written to the injected defaults, not to the app's.
        let versionKey = network == "mainnet" ? kExploreDatabaseLastVersionMainnet : kExploreDatabaseLastVersionTestnet
        XCTAssertEqual(defaults.double(forKey: versionKey), 500)
        XCTAssertNotNil(defaults.string(forKey: kExploreDatabaseInstalledArchiveKey))
        XCTAssertNotEqual(UserDefaults.standard.double(forKey: versionKey), 500)
    }

    func testAMissingLiveFileIsFilledFromTheStagedOne() throws {
        XCTAssertTrue(commit(try staged("new")))

        XCTAssertEqual(text(live), "new")
        XCTAssertEqual(manager.installedDatabaseArchive, archive)
    }

    func testTheOldFilesWriteAheadLogAndSharedMemoryAreRemoved() throws {
        try "old".write(to: live, atomically: true, encoding: .utf8)
        let wal = URL(fileURLWithPath: live.path + "-wal"), shm = URL(fileURLWithPath: live.path + "-shm")
        try "wal".write(to: wal, atomically: true, encoding: .utf8)
        try "shm".write(to: shm, atomically: true, encoding: .utf8)

        XCTAssertTrue(commit(try staged("new")))

        XCTAssertFalse(FileManager.default.fileExists(atPath: wal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shm.path))
    }

    func testConnectionsLetGoBeforeTheSwapAndOpenAgainAfterIt() throws {
        try "old".write(to: live, atomically: true, encoding: .utf8)
        manager.installedDatabaseArchive = "explore-v4.db"
        XCTAssertEqual(manager.installedDatabaseArchive, "explore-v4.db", "the marker reads back, so nil below means dropped")
        let wal = URL(fileURLWithPath: live.path + "-wal")
        try "wal".write(to: wal, atomically: true, encoding: .utf8)
        var events: [String] = []
        let will = center.addObserver(forName: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification,
                                      object: nil, queue: nil) { [self] _ in
            // The connection lets go while the old log is still on disk; removing it earlier would pull it out
            // from under SQLite.
            events.append("will:\(text(live) ?? "-"):marker=\(manager.installedDatabaseArchive ?? "nil")"
                + ":wal=\(FileManager.default.fileExists(atPath: wal.path))")
        }
        let did = center.addObserver(forName: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification,
                                     object: nil, queue: nil) { [self] _ in
            events.append("did:\(text(live) ?? "-"):marker=\(manager.installedDatabaseArchive ?? "nil")"
                + ":wal=\(FileManager.default.fileExists(atPath: wal.path))")
        }
        defer { center.removeObserver(will); center.removeObserver(did) }

        XCTAssertTrue(commit(try staged("new")))

        XCTAssertEqual(events, ["will:old:marker=nil:wal=true", "did:new:marker=\(archive):wal=false"],
                       "the file is still the old one and the marker already dropped when connections are told to let go")
    }

    func testAnInstallForTheOtherNetworkIsRefusedWithNothingTouched() throws {
        try "old".write(to: live, atomically: true, encoding: .utf8)
        manager.installedDatabaseArchive = archive
        let other = network == "mainnet" ? "testnet" : "mainnet"
        var posted = 0
        let versionBefore = manager.exploreDatabaseLastVersion, timestampBefore = manager.exploreDatabaseLastSyncTimestamp
        let tokens = [ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification,
                      ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification].map {
            center.addObserver(forName: $0, object: nil, queue: nil) { _ in posted += 1 }
        }
        defer { tokens.forEach(center.removeObserver) }
        let new = try staged("new")

        XCTAssertFalse(commit(new, network: other))

        XCTAssertEqual(text(live), "old")
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path), "the staged file is left for the caller to remove")
        XCTAssertEqual(manager.installedDatabaseArchive, archive, "the marker is not dropped for an install that does not happen")
        XCTAssertEqual(posted, 0, "connections are not told to let go for an install that does not happen")
        XCTAssertEqual(manager.exploreDatabaseLastVersion, versionBefore)
        XCTAssertEqual(manager.exploreDatabaseLastSyncTimestamp, timestampBefore)
    }

    func testAFailedSwapKeepsTheLiveFileDropsTheMarkerAndOpensConnectionsAgain() throws {
        try "old".write(to: live, atomically: true, encoding: .utf8)
        manager.installedDatabaseArchive = archive
        XCTAssertEqual(manager.installedDatabaseArchive, archive, "the marker reads back, so nil below means dropped")
        let wal = URL(fileURLWithPath: live.path + "-wal")
        try "wal".write(to: wal, atomically: true, encoding: .utf8)
        var didUpdate = 0
        let token = center.addObserver(
            forName: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil, queue: nil) { _ in didUpdate += 1 }
        defer { center.removeObserver(token) }
        let versionBefore = manager.exploreDatabaseLastVersion, timestampBefore = manager.exploreDatabaseLastSyncTimestamp
        let missing = folder.appendingPathComponent("no-such-staging").appendingPathComponent(kExploreDashDatabaseName)

        XCTAssertFalse(commit(missing))

        XCTAssertEqual(text(live), "old")
        XCTAssertNil(manager.installedDatabaseArchive, "unknown archive: the next sync downloads again")
        XCTAssertEqual(didUpdate, 1, "the connection opens again on what is on disk")
        if case .error = manager.syncState {} else { XCTFail("a failed swap shows as a sync error") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: wal.path), "the old log is gone before the swap is tried")
        XCTAssertEqual(manager.exploreDatabaseLastVersion, versionBefore, "the version is not recorded for a failed swap")
        XCTAssertEqual(manager.exploreDatabaseLastSyncTimestamp, timestampBefore, "nor the sync time")
    }
}
