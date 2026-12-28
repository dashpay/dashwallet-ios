//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Firebase
import Foundation
import SSZipArchive

private let logger = AppLogger(category: "explore-database-sync-manager")

private let fileName = "explore"

private let timestampKey = "Data-Timestamp"
private let checksumKey = "Data-Checksum"

// TODO: Move it to plist and note in release process
let bundleExploreDatabaseSyncTime: TimeInterval = 1689686772332/1000

// MARK: - ExploreDatabaseSyncManager

public class ExploreDatabaseSyncManager {

    enum State {
        case inititialing
        case fetchingInfo
        case syncing
        case synced(Date)
        case error(Date, Error?)
    }

    static let databaseHasBeenUpdatedNotification = NSNotification.Name(rawValue: "databaseHasBeenUpdatedNotification")
    /// Posted right before `explore.db` is replaced on disk, so open connections can let go of the
    /// file first. Overwriting it underneath a live SQLite connection corrupts the database.
    static let databaseWillBeUpdatedNotification = NSNotification.Name(rawValue: "databaseWillBeUpdatedNotification")

    private let storage = Storage.storage()

    /// Where `explore.db` lives, where the sync bookkeeping is kept and where the swap is announced.
    /// The app uses the defaults; tests give their own so they never touch the app's file, defaults or
    /// open connections. Only the two swap notifications use `notificationCenter`; the network-change
    /// observer that `start()` adds stays on the default center.
    private let documentsDirectory: URL?
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter

    /// The archive this app version reads for a network. Its name is also what the installed-file
    /// marker records, so a file from another network or an older archive version is replaced.
    static func archiveName(network: String) -> String {
        network == "mainnet" ? "explore-v5.db" : "explore-v5-testnet.db"
    }

    // Built per sync from the snapshotted network, so a mainnet/testnet switch always targets the
    // current network's archive. Caching this in `init()` meant the singleton kept downloading the
    // launch-network's database after a chain switch, so the wrong network's merchants stayed on disk.
    private func storageRef(archive: String) -> StorageReference {
        storage.reference(forURL: "gs://dash-wallet-firebase.appspot.com/explore/\(archive)")
    }

    private var timer: Timer!

    private var databaseVersion: Double = 0
    private var lastSync: Double = 0

    var syncState: State
    var lastServerUpdateDate: Date { Date(timeIntervalSince1970: exploreDatabaseLastVersion) }

    // Network the sync bookkeeping expects, from the SDK (DWEnvironment is frozen post-M6).
    var currentNetworkName: String {
        WalletEnvironment.isMainnet ? "mainnet" : "testnet"
    }

    // Archive whose data currently sits in the shared explore.db (`archiveName(network:)`). Both
    // networks share that one file while the sync bookkeeping (`versionKey`) is per network, and an
    // archive of a newer version may carry an older timestamp than the one already installed (the
    // first mainnet v5 did). Either way the saved version reads as up to date while the file on disk
    // holds other data, so this marker is what forces the re-download after a chain switch, an
    // archive version change, or an older build writing the file. It is nil when unknown.
    var installedDatabaseArchive: String? {
        get {
            let stored = defaults.string(forKey: kExploreDatabaseInstalledArchiveKey)
            let legacyNetwork = defaults.string(forKey: kExploreDatabaseLegacyInstalledNetworkKey)
            return Self.installedArchive(stored: stored, legacyNetwork: legacyNetwork,
                                         versions: Self.versionKeyValues(defaults))
        }
        set {
            let stamp = newValue.map { Self.archiveStamp(archive: $0, versions: Self.versionKeyValues(defaults)) }
            defaults.setValue(stamp, forKey: kExploreDatabaseInstalledArchiveKey)
            // Builds before v5 read only this network marker. Left in place, a build installed over
            // this one would take the v5 file for its own v4 data and keep it; without the marker it
            // downloads its own archive.
            defaults.removeObject(forKey: kExploreDatabaseLegacyInstalledNetworkKey)
        }
    }

    private var networkDidChangeObserver: NSObjectProtocol?

    init(documentsDirectory: URL? = nil, defaults: UserDefaults = .standard,
         notificationCenter: NotificationCenter = .default) {
        self.documentsDirectory = documentsDirectory
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        syncState = .inititialing
    }

    public func start() {
        syncIfNeeded()

        // A chain switch at runtime otherwise goes unnoticed until the next launch: the
        // version check only runs from here and the 24h timer. Re-run it on a network
        // change so the installedDatabaseArchive mismatch forces a same-session re-download.
        networkDidChangeObserver = NotificationCenter.default.addObserver(
            forName: NSNotification.Name.DWCurrentNetworkDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.syncIfNeeded()
        }

        // Try to sync every 24h
        timer = Timer.scheduledTimer(withTimeInterval: 60*60*24, repeats: true) { [weak self] _ in
            self?.syncIfNeeded()
        }
    }

    /// One sync runs at a time: two overlapping syncs of one archive would both unzip and swap explore.db.
    /// Read and written on the main thread only.
    private var syncGate = SyncGate()

    /// Every exit of a sync ends it here.
    private func syncDidEnd() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.syncGate.end() { self.syncIfNeeded() }
        }
    }

    private func syncIfNeeded() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.syncIfNeeded() }
            return
        }
        guard syncGate.request() else {
            DWLogger.log("ExploreDash: sync requested while one runs, it runs again after")
            return
        }
        syncState = .fetchingInfo

        // Snapshot the network and its storage reference for the whole operation. `storageRef`
        // and `currentNetworkName` are computed from the live chain, so a switch between the
        // metadata fetch, the data fetch and the marker save would otherwise mix one archive's
        // timestamp/checksum with another's bytes, or record the marker for a network whose
        // archive was never extracted. Everything below uses this snapshot, and each async hop
        // bails if the chain has moved on — the switch's request runs once this sync ends.
        let syncNetwork = currentNetworkName
        let syncArchive = Self.archiveName(network: syncNetwork)
        let syncStorageRef = storageRef(archive: syncArchive)

        syncStorageRef.getMetadata { [weak self] metadata, _ in
            guard let wSelf = self else { return }
            guard syncNetwork == wSelf.currentNetworkName else {
                wSelf.syncDidEnd()
                return
            }

            guard let metadata else {
                DWLogger.log("ExploreDash: archive metadata not read (\(syncArchive))")
                wSelf.syncState = .error(Date(), nil)
                wSelf.syncDidEnd()
                return
            }

            guard let timestamp = metadata.customMetadata?[timestampKey],
                  let timeIntervalMillesecond = TimeInterval(timestamp) else {
                DWLogger.log("ExploreDash: archive metadata has no readable timestamp (\(syncArchive))")
                wSelf.syncState = .error(Date(), nil)
                wSelf.syncDidEnd()
                return
            }

            let installedArchive = wSelf.installedDatabaseArchive
            let decision = Self.syncDecision(localDatabaseExists: wSelf.hasLocalExploreDatabase(),
                                             installedArchive: installedArchive,
                                             archive: syncArchive,
                                             serverVersion: timeIntervalMillesecond / 1000,
                                             installedVersion: wSelf.exploreDatabaseLastVersion)
            switch decision {
            case .upToDate:
                wSelf.syncState = .synced(Date())
                wSelf.syncDidEnd()
                return
            case .downloadMissingFile:
                DWLogger.log("ExploreDash: local explore.db missing, forcing cloud database download")
            case .downloadOtherArchive:
                let installed = installedArchive ?? "an unknown archive"
                DWLogger.log("ExploreDash: explore.db holds \(installed), current archive is \(syncArchive)"
                    + " — forcing download")
            case .downloadNewerVersion:
                break
            }
            wSelf.downloadDatabase(metadata: metadata, network: syncNetwork, archive: syncArchive,
                                   storageRef: syncStorageRef)
        }
    }

    /// Lets one sync run at a time. A request that arrives while one runs (a chain switch, the timer) is
    /// remembered, and run once when the running one ends.
    struct SyncGate {
        private var isRunning = false
        private var isRequestedAgain = false

        /// True when the caller may start a sync now.
        mutating func request() -> Bool {
            if isRunning {
                isRequestedAgain = true
                return false
            }
            isRunning = true
            return true
        }

        /// Ends the running sync; true when another was requested meanwhile.
        mutating func end() -> Bool {
            isRunning = false
            defer { isRequestedAgain = false }
            return isRequestedAgain
        }
    }

    enum SyncDecision: Equatable {
        case upToDate
        case downloadMissingFile
        case downloadOtherArchive
        case downloadNewerVersion
    }

    /// The version-key values every build has written: per network (8.4.2 and later) and the
    /// unsuffixed key (8.4.0 and earlier). Any build that writes explore.db writes one of them.
    struct VersionKeyValues: Equatable {
        let mainnet: Double
        let testnet: Double
        let unsuffixed: Double
    }

    static func versionKeyValues(_ defaults: UserDefaults) -> VersionKeyValues {
        VersionKeyValues(mainnet: defaults.double(forKey: kExploreDatabaseLastVersionMainnet),
                         testnet: defaults.double(forKey: kExploreDatabaseLastVersionTestnet),
                         unsuffixed: defaults.double(forKey: kExploreDatabaseLastVersion))
    }

    /// The marker this build stores after installing an archive: its name with the version keys as
    /// they stand right after the install.
    static func archiveStamp(archive: String, versions: VersionKeyValues) -> String {
        "\(archive)|\(versions.mainnet)|\(versions.testnet)|\(versions.unsuffixed)"
    }

    /// The archive of the installed explore.db, or nil when it is not known. It is known only while
    /// no other build has written the file since this one installed it:
    /// - a build before v5 that writes the network marker leaves it (this build removes it);
    /// - any build that writes the file changes a version key, so the stored stamp no longer matches.
    static func installedArchive(stored: String?, legacyNetwork: String?, versions: VersionKeyValues) -> String? {
        guard legacyNetwork == nil, let stored,
              let archive = stored.split(separator: "|", omittingEmptySubsequences: false).first.map(String.init),
              stored == archiveStamp(archive: archive, versions: versions) else { return nil }
        return archive
    }

    /// Whether the archive on the server replaces the installed explore.db.
    /// - A missing file is downloaded whatever the saved version says (a schema mismatch removed it),
    ///   so the app does not fall back to an in-memory database.
    /// - A file from another archive (the other network's, or an older archive version) is downloaded
    ///   too: its saved version belongs to that archive, so comparing it would read as up to date.
    /// - Otherwise only a newer server version is downloaded.
    static func syncDecision(localDatabaseExists: Bool, installedArchive: String?, archive: String,
                             serverVersion: TimeInterval, installedVersion: TimeInterval) -> SyncDecision {
        guard localDatabaseExists else { return .downloadMissingFile }
        guard installedArchive == archive else { return .downloadOtherArchive }
        return serverVersion > installedVersion ? .downloadNewerVersion : .upToDate
    }

    deinit {
        timer?.invalidate()
        timer = nil
        if let networkDidChangeObserver {
            NotificationCenter.default.removeObserver(networkDidChangeObserver)
        }
    }

    static let share = ExploreDatabaseSyncManager()
}

extension ExploreDatabaseSyncManager {
    private func downloadDatabase(metadata: StorageMetadata, network: String, archive: String, storageRef: StorageReference) {
        guard let timestamp = metadata.customMetadata?[timestampKey],
              let checksum = metadata.customMetadata?[checksumKey],
              let timeIntervalMillesecond = TimeInterval(timestamp) else {
            syncState = .error(Date(), nil)
            syncDidEnd()
            return
        }

        syncState = .syncing
        let fileName = network == "mainnet" ? "explore-mainnet" : "explore-testnet"
        let urlToSave = getDocumentsDirectory().appendingPathComponent("\(fileName)-\(timestamp)-\(UUID().uuidString).zip")

        // The same snapshot's reference the metadata came from, so timestamp/checksum and bytes
        // always describe one archive.
        storageRef.getData(maxSize: metadata.size) { [weak self] data, error in
            let date = Date()
            let now = date.timeIntervalSince1970

            if let e = error {
                self?.syncState = .error(date, e)
                self?.syncDidEnd()
            } else {
                try? data?.write(to: urlToSave)
                
                Task {
                    // The zip and the staging folder go on every exit.
                    var staging: URL?
                    defer {
                        try? FileManager.default.removeItem(at: URL(fileURLWithPath: urlToSave.path))
                        if let staging { try? FileManager.default.removeItem(at: staging) }
                        self?.syncDidEnd()
                    }

                    do {
                        // The chain may have switched while the archive downloaded. Installing now
                        // would put the wrong network's data in explore.db and save a marker that
                        // hides the mismatch; the switch already scheduled a fresh sync.
                        guard let wSelf = self, network == wSelf.currentNetworkName else { return }

                        // The archive unzips beside the live `explore.db`, never over it, so a failure
                        // anywhere before `commitInstall` leaves the live file, the marker and the
                        // connection as they were.
                        let stagingURL = try FileManager.default.url(
                            for: .itemReplacementDirectory, in: .userDomainMask,
                            appropriateFor: wSelf.getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName),
                            create: true)
                        staging = stagingURL
                        try await wSelf.unzipFile(at: urlToSave.path, to: stagingURL, password: checksum)

                        // What came out must be a file the app can read.
                        let stagedURL = stagingURL.appendingPathComponent(kExploreDashDatabaseName)
                        guard FileManager.default.fileExists(atPath: stagedURL.path),
                              !ExploreDatabaseConnection.hasOutdatedSchema(at: stagedURL) else {
                            throw ExploreDatabaseSyncError.unusableArchive(archive)
                        }

                        let committed = await MainActor.run {
                            wSelf.commitInstall(staged: stagedURL, network: network, archive: archive,
                                                version: timeIntervalMillesecond / 1000, syncTimestamp: now)
                        }
                        if committed { wSelf.syncState = .synced(date) }
                    } catch {
                        logger.warning("ExploreDash: failed to open DB archive: \(error)")
                        self?.syncState = .error(Date(), error)
                    }
                }
            }
        }
    }

    /// Puts the staged file in place of `explore.db` and records it, in one step on the main thread. Order:
    /// the marker is dropped first (a kill from here on leaves "unknown archive", which downloads again),
    /// the connection lets go, the file is swapped atomically, then the version keys and the marker are
    /// written for the snapshotted network and the connection opens again. Returns false, with nothing
    /// touched, when the chain switched meanwhile, and false after a failed swap.
    @MainActor
    func commitInstall(staged: URL, network: String, archive: String, version: TimeInterval,
                       syncTimestamp: TimeInterval) -> Bool {
        guard network == currentNetworkName else { return false }

        let live = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName)
        installedDatabaseArchive = nil
        notificationCenter.post(name: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification, object: nil)
        // The -wal/-shm sidecars describe the *old* file, and SQLite replaying that WAL against the new
        // one is what produces "database disk image is malformed".
        removeDatabaseSidecars()

        do {
            if FileManager.default.fileExists(atPath: live.path) {
                _ = try FileManager.default.replaceItemAt(live, withItemAt: staged)
            } else {
                try FileManager.default.moveItem(at: staged, to: live)
            }
        } catch {
            logger.warning("ExploreDash: failed to replace explore.db: \(error)")
            syncState = .error(Date(), error)
            // Opens the connection on whatever is on disk again.
            notificationCenter.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
            return false
        }

        exploreDatabaseLastSyncTimestamp = syncTimestamp
        exploreDatabaseLastVersion = version
        installedDatabaseArchive = archive
        notificationCenter.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
        return true
    }

    enum ExploreDatabaseSyncError: Error {
        /// The archive unzipped, but its `explore.db` is missing or has an outdated schema. The live file
        /// is untouched.
        case unusableArchive(String)
    }

    private func unzipFile(at path: String, to urlToUnzip: URL, password: String) async throws {
        
        return try await withCheckedThrowingContinuation { continuation in
            SSZipArchive.unzipFile(atPath: path, toDestination: urlToUnzip.path, preserveAttributes: true, overwrite: true,
                                    nestedZipLevel: 0, password: password, error: nil, delegate: nil,
                                    progressHandler: nil) { path, success, error in
                if success {
                    continuation.resume()
                } else {
                    let errorToThrow = error ?? NSError(domain: "ExploreDatabaseSyncManager", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Failed to unzip archive", comment: "Explore: merchant database update error"),
                    ])
                    continuation.resume(throwing: errorToThrow)
                }
            }
        }
    }

    private func getDocumentsDirectory() -> URL {
        if let documentsDirectory { return documentsDirectory }
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0]
    }

    private func hasLocalExploreDatabase() -> Bool {
        let localDbPath = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName).path
        return FileManager.default.fileExists(atPath: localDbPath)
    }

    /// Deletes the write-ahead log and shared-memory files left behind by the database we are about
    /// to replace. They are only valid for the file they were written against.
    private func removeDatabaseSidecars() {
        let dbPath = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName).path

        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbPath + suffix)
        }
    }
}

private let kExploreDatabaseLastSyncTimestampKey = "kExploreDatabaseLastSyncTimestampKey"
let kExploreDatabaseLastVersion = "kExploreDatabaseLastVersion"
let kExploreDatabaseLastVersionMainnet = "kExploreDatabaseLastVersion_Mainnet"
let kExploreDatabaseLastVersionTestnet = "kExploreDatabaseLastVersion_Testnet"
let kExploreDatabaseInstalledArchiveKey = "kExploreDatabaseInstalledArchive"
let kExploreDatabaseLegacyInstalledNetworkKey = "kExploreDatabaseInstalledNetwork"

extension ExploreDatabaseSyncManager {
    // Network-specific UserDefaults keys
    private var syncTimestampKey: String {
        let isMainnet = WalletEnvironment.isMainnet
        return isMainnet ? "kExploreDatabaseLastSyncTimestampKey_Mainnet" : "kExploreDatabaseLastSyncTimestampKey_Testnet"
    }

    private var versionKey: String {
        let isMainnet = WalletEnvironment.isMainnet
        return isMainnet ? kExploreDatabaseLastVersionMainnet : kExploreDatabaseLastVersionTestnet
    }

    var exploreDatabaseLastSyncTimestamp: TimeInterval {
        set {
            defaults.setValue(newValue, forKey: syncTimestampKey)
        }
        get {
            let value = defaults.double(forKey: syncTimestampKey)
            return value == 0 ? bundleExploreDatabaseSyncTime : value
        }
    }

    var exploreDatabaseLastVersion: TimeInterval {
        set {
            defaults.setValue(newValue, forKey: versionKey)
        }
        get {
            let value = defaults.double(forKey: versionKey)
            return value == 0 ? bundleExploreDatabaseSyncTime : value
        }
    }
}
