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
    private var currentNetworkName: String {
        WalletEnvironment.isMainnet ? "mainnet" : "testnet"
    }

    // Archive whose data currently sits in the shared explore.db (`archiveName(network:)`). Both
    // networks share that one file while the sync bookkeeping (`versionKey`) is per network, and an
    // archive of a newer version may carry an older timestamp than the one already installed (the
    // first mainnet v5 did). Either way the saved version reads as up to date while the file on disk
    // holds other data, so this marker is what forces the re-download after a chain switch, an
    // archive version change, or an older build writing the file. It is nil when unknown.
    private var installedDatabaseArchive: String? {
        get {
            let defaults = UserDefaults.standard
            let stored = defaults.string(forKey: kExploreDatabaseInstalledArchiveKey)
            let legacyNetwork = defaults.string(forKey: kExploreDatabaseLegacyInstalledNetworkKey)
            return Self.installedArchive(stored: stored, legacyNetwork: legacyNetwork,
                                         versions: Self.versionKeyValues(defaults))
        }
        set {
            let defaults = UserDefaults.standard
            let stamp = newValue.map { Self.archiveStamp(archive: $0, versions: Self.versionKeyValues(defaults)) }
            defaults.setValue(stamp, forKey: kExploreDatabaseInstalledArchiveKey)
            // Builds before v5 read only this network marker. Left in place, a build installed over
            // this one would take the v5 file for its own v4 data and keep it; without the marker it
            // downloads its own archive.
            defaults.removeObject(forKey: kExploreDatabaseLegacyInstalledNetworkKey)
        }
    }

    private var networkDidChangeObserver: NSObjectProtocol?

    init() {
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

    private func syncIfNeeded() {
        syncState = .fetchingInfo

        // Snapshot the network and its storage reference for the whole operation. `storageRef`
        // and `currentNetworkName` are computed from the live chain, so a switch between the
        // metadata fetch, the data fetch and the marker save would otherwise mix one archive's
        // timestamp/checksum with another's bytes, or record the marker for a network whose
        // archive was never extracted. Everything below uses this snapshot, and each async hop
        // bails if the chain has moved on — the switch already scheduled its own syncIfNeeded.
        let syncNetwork = currentNetworkName
        let syncArchive = Self.archiveName(network: syncNetwork)
        let syncStorageRef = storageRef(archive: syncArchive)

        syncStorageRef.getMetadata { [weak self] metadata, _ in
            guard let wSelf = self else { return }
            guard syncNetwork == wSelf.currentNetworkName else { return }

            guard let metadata else {
                wSelf.syncState = .error(Date(), nil)
                return
            }

            guard let timestamp = metadata.customMetadata?[timestampKey],
                  let timeIntervalMillesecond = TimeInterval(timestamp) else {
                wSelf.syncState = .error(Date(), nil)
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
        timer.invalidate()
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
            return
        }

        syncState = .syncing
        let fileName = network == "mainnet" ? "explore-mainnet" : "explore-testnet"
        let urlToSave = getDocumentsDirectory().appendingPathComponent("\(fileName)-\(timestamp).zip")

        // The same snapshot's reference the metadata came from, so timestamp/checksum and bytes
        // always describe one archive.
        storageRef.getData(maxSize: metadata.size) { [weak self] data, error in
            let date = Date()
            let now = date.timeIntervalSince1970

            if let e = error {
                self?.syncState = .error(date, e)
            } else {
                try? data?.write(to: urlToSave)
                
                Task {
                    do {
                        // The chain may have switched while the archive downloaded. Unzipping now
                        // would overwrite explore.db with the wrong network's data and save a
                        // marker that hides the mismatch; the switch already scheduled a fresh
                        // sync, so drop this one instead.
                        guard network == self?.currentNetworkName else {
                            try? FileManager.default.removeItem(at: URL(fileURLWithPath: urlToSave.path))
                            return
                        }

                        // From here the archive unzips over the live `explore.db`, and however this
                        // ends the zip goes, the marker is forgotten (so a sync that follows reads the
                        // file as of an unknown archive and downloads), and the connection, which the
                        // notification below lets go, is opened again on what is on disk.
                        var installed = false
                        defer {
                            try? FileManager.default.removeItem(at: URL(fileURLWithPath: urlToSave.path))
                            if !installed {
                                NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
                            }
                        }
                        self?.installedDatabaseArchive = nil

                        // The archive unzips straight over the live `explore.db`. Let the open
                        // connection go first, and drop the -wal/-shm sidecars: they describe the
                        // *old* file, and SQLite replaying that WAL against the new one is what
                        // produces "database disk image is malformed".
                        await MainActor.run {
                            NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification, object: nil)
                        }
                        self?.removeDatabaseSidecars()

                        try await self?.unzipFile(at: urlToSave.path, password: checksum)

                        // The chain may have switched while the archive unzipped: the version keys
                        // and the marker below are per live network, so writing them now would file
                        // this archive's timestamp under the other network. The switch already
                        // scheduled its own sync, which finds no marker and downloads.
                        guard network == self?.currentNetworkName else { return }

                        // What came out must be a file the app can read. Otherwise it is removed
                        // (the connection then uses the empty stand-in, the sync banner shows, and
                        // the next sync downloads the missing file) and no version or marker is saved.
                        let installedURL = self?.getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName)
                        guard let installedURL, FileManager.default.fileExists(atPath: installedURL.path),
                              !ExploreDatabaseConnection.hasOutdatedSchema(at: installedURL) else {
                            self?.removeExploreDatabaseFiles()
                            throw ExploreDatabaseSyncError.unusableArchive(archive)
                        }

                        self?.exploreDatabaseLastSyncTimestamp = now
                        self?.exploreDatabaseLastVersion = timeIntervalMillesecond / 1000
                        self?.installedDatabaseArchive = archive
                        self?.syncState = .synced(date)
                        installed = true

                        NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
                    } catch {
                        logger.warning("ExploreDash: failed to open DB archive: \(error)")
                        self?.syncState = .error(Date(), error)
                    }
                }
            }
        }
    }

    enum ExploreDatabaseSyncError: Error {
        /// The archive unzipped, but its `explore.db` is missing or has an outdated schema.
        case unusableArchive(String)
    }

    private func unzipFile(at path: String, password: String) async throws {
        let urlToUnzip = self.getDocumentsDirectory()
        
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
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0]
    }

    private func hasLocalExploreDatabase() -> Bool {
        let localDbPath = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName).path
        return FileManager.default.fileExists(atPath: localDbPath)
    }

    /// Deletes the write-ahead log and shared-memory files left behind by the database we are about
    /// to replace. They are only valid for the file they were written against.
    /// Deletes `explore.db` and its sidecars.
    private func removeExploreDatabaseFiles() {
        let dbPath = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName).path

        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbPath + suffix)
        }
    }

    private func removeDatabaseSidecars() {
        let dbPath = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName).path

        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: dbPath + suffix)
        }
    }
}

private let kExploreDatabaseLastSyncTimestampKey = "kExploreDatabaseLastSyncTimestampKey"
private let kExploreDatabaseLastVersion = "kExploreDatabaseLastVersion"
private let kExploreDatabaseLastVersionMainnet = "kExploreDatabaseLastVersion_Mainnet"
private let kExploreDatabaseLastVersionTestnet = "kExploreDatabaseLastVersion_Testnet"
private let kExploreDatabaseInstalledArchiveKey = "kExploreDatabaseInstalledArchive"
private let kExploreDatabaseLegacyInstalledNetworkKey = "kExploreDatabaseInstalledNetwork"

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
            UserDefaults.standard.setValue(newValue, forKey: syncTimestampKey)
        }
        get {
            let value = UserDefaults.standard.double(forKey: syncTimestampKey)
            return value == 0 ? bundleExploreDatabaseSyncTime : value
        }
    }

    var exploreDatabaseLastVersion: TimeInterval {
        set {
            UserDefaults.standard.setValue(newValue, forKey: versionKey)
        }
        get {
            let value = UserDefaults.standard.double(forKey: versionKey)
            return value == 0 ? bundleExploreDatabaseSyncTime : value
        }
    }
}
