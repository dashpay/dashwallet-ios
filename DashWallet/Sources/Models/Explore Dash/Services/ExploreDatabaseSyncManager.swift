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

private let fileName = "explore"

/// Schema of the published file this build reads. Version 5 adds `merchant.country`,
/// `merchant.currency` and `gift_card_providers.currency`; version 4 stays US only.
private let exploreDatabaseSchemaVersion = 5
/// Published where schema 5 is not (testnet today). The app reads it as a US-only file.
private let exploreDatabaseFallbackSchemaVersion = 4

private enum ExploreDatabaseRefusal: Error {
    case incompleteSchema
    case unusable
    case older
    case networkChanged
    case reported
}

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

    // Built per sync so a mainnet/testnet switch always targets the current network's archive.
    private func storageRef(network: String, schema: Int) -> StorageReference {
        let databasePath = network == "mainnet"
            ? "gs://dash-wallet-firebase.appspot.com/explore/explore-v\(schema).db"
            : "gs://dash-wallet-firebase.appspot.com/explore/explore-v\(schema)-testnet.db"
        return storage.reference(forURL: databasePath)
    }

    private var timer: Timer!

    private var databaseVersion: Double = 0
    private var lastSync: Double = 0

    var syncState: State
    var lastServerUpdateDate: Date {
        // of the file on disk: after a chain switch it still holds the other network's catalog
        let version = installedVersion(network: installedDatabaseNetwork ?? currentNetworkName,
                                       schema: installedDatabaseSchema)
        return Date(timeIntervalSince1970: version == 0 ? bundleExploreDatabaseSyncTime : version)
    }

    // Network the sync bookkeeping expects, from the SDK (DWEnvironment is frozen post-M6).
    private var currentNetworkName: String {
        WalletEnvironment.isMainnet ? "mainnet" : "testnet"
    }

    // Network whose data currently sits in the shared explore.db. Both networks share that one
    // file while the sync bookkeeping (`versionKey`) is per-network, so after a chain switch the
    // saved version reads as up to date while the file on disk still holds the other network's
    // merchants. This marker is what lets a chain switch force a re-download.
    private var installedDatabaseNetwork: String? {
        get { UserDefaults.standard.string(forKey: kExploreDatabaseInstalledNetworkKey) }
        set { UserDefaults.standard.setValue(newValue, forKey: kExploreDatabaseInstalledNetworkKey) }
    }

    // Read from the file itself: an older build installed in between replaces the file
    // without knowing about any marker this build would save.
    private var installedDatabaseSchema: Int {
        let url = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName)
        return ExploreDatabaseConnection.hasSchema5Columns(at: url)
            ? exploreDatabaseSchemaVersion
            : exploreDatabaseFallbackSchemaVersion
    }

    private var networkDidChangeObserver: NSObjectProtocol?

    init() {
        syncState = .inititialing
    }

    public func start() {
        syncIfNeeded()

        // A chain switch at runtime otherwise goes unnoticed until the next launch: the
        // version check only runs from here and the 24h timer. Re-run it on a network
        // change so the installedDatabaseNetwork mismatch forces a same-session re-download.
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

        // Snapshot the network and its storage reference for the whole operation. The reference
        // and `currentNetworkName` are computed from the live chain, so a switch between the
        // metadata fetch, the data fetch and the marker save would otherwise mix one archive's
        // timestamp/checksum with another's bytes, or record the marker for a network whose
        // archive was never extracted. Everything below uses this snapshot, and each async hop
        // bails if the chain has moved on — the switch already scheduled its own syncIfNeeded.
        let syncNetwork = currentNetworkName
        fetchMetadata(network: syncNetwork, schema: exploreDatabaseSchemaVersion)
    }

    private func fetchMetadata(network syncNetwork: String, schema syncSchema: Int) {
        let syncStorageRef = storageRef(network: syncNetwork, schema: syncSchema)

        syncStorageRef.getMetadata { [weak self] metadata, error in
            guard let wSelf = self else { return }
            guard syncNetwork == wSelf.currentNetworkName else { return }

            if syncSchema != exploreDatabaseFallbackSchemaVersion,
               let error = error as NSError?,
               error.domain == StorageErrorDomain,
               error.code == StorageErrorCode.objectNotFound.rawValue {
                DWLogger.log("ExploreDash: no schema \(syncSchema) file for \(syncNetwork), using schema \(exploreDatabaseFallbackSchemaVersion)")
                wSelf.fetchMetadata(network: syncNetwork, schema: exploreDatabaseFallbackSchemaVersion)
                return
            }

            guard let metadata else {
                wSelf.syncState = .error(Date(), error)
                return
            }

            guard let timestamp = metadata.customMetadata?[timestampKey],
                  let timeIntervalMillesecond = TimeInterval(timestamp) else {
                wSelf.syncState = .error(Date(), nil)
                return
            }

            let timeInterval = timeIntervalMillesecond/1000
            let installedVersion = wSelf.installedVersion(network: syncNetwork, schema: syncSchema)
            let localDatabaseExists = wSelf.hasLocalExploreDatabase()

            // If local DB is missing (e.g. removed due to schema mismatch), force download
            // regardless of saved version timestamp to avoid falling back to in-memory DB.
            if !localDatabaseExists {
                DWLogger.log("ExploreDash: local explore.db missing, forcing cloud database download")
                wSelf.downloadDatabase(metadata: metadata, network: syncNetwork, schema: syncSchema, storageRef: syncStorageRef)
                return
            }

            // The file on disk may belong to the other network (the chain was switched since it was
            // downloaded). Its version is tracked under that network's key, so the check below would
            // read as up to date and leave us serving the wrong network's merchants.
            if wSelf.installedDatabaseNetwork != syncNetwork {
                DWLogger.log("ExploreDash: explore.db belongs to \(wSelf.installedDatabaseNetwork ?? "an unknown network"), current network is \(syncNetwork) — forcing download")
                wSelf.downloadDatabase(metadata: metadata, network: syncNetwork, schema: syncSchema, storageRef: syncStorageRef)
                return
            }

            // A fallback file never replaces a working newer catalog of this network
            if ExploreDatabaseSyncManager.isDowngrade(incoming: syncSchema, installed: wSelf.installedDatabaseSchema) {
                DWLogger.log("ExploreDash: keeping the schema \(wSelf.installedDatabaseSchema) explore.db, only schema \(syncSchema) is published")
                wSelf.syncState = .synced(Date())
                return
            }

            if wSelf.installedDatabaseSchema != syncSchema {
                DWLogger.log("ExploreDash: explore.db has schema \(wSelf.installedDatabaseSchema), the published file has \(syncSchema) — forcing download")
                wSelf.downloadDatabase(metadata: metadata, network: syncNetwork, schema: syncSchema, storageRef: syncStorageRef)
                return
            }

            guard timeInterval > installedVersion else {
                wSelf.syncState = .synced(Date())
                return
            }

            wSelf.downloadDatabase(metadata: metadata, network: syncNetwork, schema: syncSchema, storageRef: syncStorageRef)
        }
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
    private func downloadDatabase(metadata: StorageMetadata, network: String, schema: Int, storageRef: StorageReference) {
        guard let timestamp = metadata.customMetadata?[timestampKey],
              let checksum = metadata.customMetadata?[checksumKey],
              let timeIntervalMillesecond = TimeInterval(timestamp) else {
            syncState = .error(Date(), nil)
            return
        }

        syncState = .syncing
        // each refresh owns its archive and extraction: one started by a network switch must not
        // delete or replace the files another is still working on
        let staging = ExploreDatabaseSyncManager.newStagingDirectory()
        let urlToSave = staging.appendingPathComponent("explore.zip")

        // The same snapshot's reference the metadata came from, so timestamp/checksum and bytes
        // always describe one archive.
        storageRef.getData(maxSize: metadata.size) { [weak self] data, error in
            let date = Date()
            let now = date.timeIntervalSince1970

            if let e = error {
                self?.syncState = .error(date, e)
            } else {
                Task {
                    defer {
                        try? FileManager.default.removeItem(at: staging)
                    }
                    do {
                        // The chain may have switched while the archive downloaded. Unzipping now
                        // would overwrite explore.db with the wrong network's data and save a
                        // marker that hides the mismatch; the switch already scheduled a fresh
                        // sync, so drop this one instead.
                        guard network == self?.currentNetworkName, let wSelf = self else {
                            return
                        }
                        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                        try (data ?? Data()).write(to: urlToSave)
                        let staged = try await wSelf.unzip(at: urlToSave.path, into: staging, password: checksum)
                        // read off the main actor: the file is private to this refresh
                        try ExploreDatabaseSyncManager.refuseUnlessComplete(staged: staged, schema: schema)
                        // Checked and installed in one main actor step, so installs never overlap
                        // and the network and version are judged at the moment the file is replaced.
                        try await MainActor.run {
                            try wSelf.installIfCurrent(staged: staged, network: network, schema: schema,
                                                       version: timeIntervalMillesecond / 1000, syncedAt: date)
                        }
                    } catch ExploreDatabaseRefusal.incompleteSchema where schema != exploreDatabaseFallbackSchemaVersion {
                        self?.fetchMetadata(network: network, schema: exploreDatabaseFallbackSchemaVersion)
                    } catch ExploreDatabaseRefusal.unusable where schema != exploreDatabaseFallbackSchemaVersion
                        && self?.hasCatalog(of: network) == false {
                        // nothing of this network to keep, so the older catalog is better than none
                        self?.fetchMetadata(network: network, schema: exploreDatabaseFallbackSchemaVersion)
                    } catch ExploreDatabaseRefusal.reported {
                        DWLogger.log("ExploreDash: replacing explore.db failed, the installed file was reopened")
                    } catch ExploreDatabaseRefusal.older {
                        // the installed file stands; a refresh that installed it has already set its own state
                        DWLogger.log("ExploreDash: the installed explore.db is newer than the downloaded one, keeping it")
                        if case .syncing = self?.syncState {
                            self?.syncState = .synced(Date())
                        }
                    } catch ExploreDatabaseRefusal.networkChanged {
                        DWLogger.log("ExploreDash: the network changed during the refresh, the new network's sync installs its own file")
                    } catch {
                        DWLogger.log("ExploreDash: failed to open DB archive: \(String(describing: error))")
                        self?.syncState = .error(Date(), error)
                    }
                }
            }
        }
    }

    /// In the system temporary directory, so a refresh cut short by the app being killed leaves
    /// nothing the OS will not clear.
    static func newStagingDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("explore-staging-\(UUID().uuidString)", isDirectory: true)
    }

    private func unzip(at path: String, into directory: URL, password: String) async throws -> URL {
        try await unzipFile(at: path, to: directory, password: password)
        return directory.appendingPathComponent(kExploreDashDatabaseName)
    }

    @MainActor
    private func installIfCurrent(staged: URL, network: String, schema: Int, version: TimeInterval, syncedAt date: Date) throws {
        guard network == currentNetworkName else {
            throw ExploreDatabaseRefusal.networkChanged
        }
        let installedHere = hasLocalExploreDatabase() && (installedDatabaseNetwork ?? network) == network
        if installedHere && ExploreDatabaseSyncManager.isDowngrade(incoming: schema, installed: installedDatabaseSchema) {
            DWLogger.log("ExploreDash: keeping the installed explore.db, the downloaded file has an older schema")
            throw ExploreDatabaseRefusal.older
        }
        // versions of different schemas are not comparable: a fallback file must not block the schema 5 one
        if installedDatabaseSchema == schema {
            try refuseUnlessNewer(network: network, schema: schema, version: version)
        }

        // The open connection lets go first: SQLite corrupts a file replaced under a live connection.
        NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseWillBeUpdatedNotification, object: nil)
        let live = getDocumentsDirectory().appendingPathComponent(kExploreDashDatabaseName)
        do {
            try ExploreDatabaseSyncManager.replaceDatabase(at: live, with: staged)
        } catch {
            // the observers reopen the file that is still in place; the state says the refresh failed
            syncState = .error(Date(), error)
            NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
            throw ExploreDatabaseRefusal.reported
        }
        // the -wal/-shm sidecars describe the old file; replayed against the new one they corrupt it
        removeDatabaseSidecars()

        exploreDatabaseLastSyncTimestamp = date.timeIntervalSince1970
        installedDatabaseNetwork = network
        if schema == exploreDatabaseSchemaVersion {
            exploreDatabaseLastVersion = version
            ExploreDatabaseSyncManager.forgetLegacyDatabaseVersions()
        } else {
            UserDefaults.standard.setValue(version, forKey: ExploreDatabaseSyncManager.legacyVersionKey(network: network))
        }
        syncState = .synced(date)

        NotificationCenter.default.post(name: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification, object: nil)
    }

    /// Replaces [live] in one step, so a failure leaves the working file in place.
    static func replaceDatabase(at live: URL, with staged: URL) throws {
        if FileManager.default.fileExists(atPath: live.path) {
            _ = try FileManager.default.replaceItemAt(live, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: live)
        }
    }

    /// The published schema 5 file on mainnet once predated the installed data and lacked
    /// `currency`; installing it replaced current merchants with year-old ones.
    static func refuseUnlessComplete(staged: URL, schema: Int) throws {
        guard ExploreDatabaseConnection.hasMerchantTable(at: staged) else {
            DWLogger.log("ExploreDash: the downloaded file has no readable merchant table, keeping the installed explore.db")
            throw ExploreDatabaseRefusal.unusable
        }
        if schema == exploreDatabaseSchemaVersion && !ExploreDatabaseConnection.hasSchema5Columns(at: staged) {
            DWLogger.log("ExploreDash: the schema \(schema) file lacks the country columns, trying schema \(exploreDatabaseFallbackSchemaVersion)")
            throw ExploreDatabaseRefusal.incompleteSchema
        }
    }

    private func refuseUnlessNewer(network: String, schema: Int, version: TimeInterval) throws {
        let installedHere = hasLocalExploreDatabase() && (installedDatabaseNetwork ?? network) == network
        if installedHere && version < installedVersion(network: network, schema: schema) {
            DWLogger.log("ExploreDash: keeping the installed explore.db, the published file is older")
            throw ExploreDatabaseRefusal.older
        }
    }

    static func isDowngrade(incoming: Int, installed: Int) -> Bool {
        return incoming < installed
    }

    private func hasCatalog(of network: String) -> Bool {
        return hasLocalExploreDatabase() && installedDatabaseNetwork == network
    }

    /// Each schema's file is versioned under its own key: a build reading schema 4 keeps the legacy one.
    func installedVersion(network: String, schema: Int) -> TimeInterval {
        if schema == exploreDatabaseSchemaVersion {
            let value = UserDefaults.standard.double(forKey: ExploreDatabaseSyncManager.schema5VersionKey(network: network))
            return value == 0 ? bundleExploreDatabaseSyncTime : value
        }
        return UserDefaults.standard.double(forKey: ExploreDatabaseSyncManager.legacyVersionKey(network: network))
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
private let kExploreDatabaseLastVersion = "kExploreDatabaseLastVersion"
private let kExploreDatabaseInstalledNetworkKey = "kExploreDatabaseInstalledNetwork"

extension ExploreDatabaseSyncManager {
    // Network-specific UserDefaults keys
    private var syncTimestampKey: String {
        let isMainnet = WalletEnvironment.isMainnet
        return isMainnet ? "kExploreDatabaseLastSyncTimestampKey_Mainnet" : "kExploreDatabaseLastSyncTimestampKey_Testnet"
    }

    // Kept apart from the keys a build reading schema 4 uses, so its bookkeeping never
    // vouches for a schema 5 file.
    private var versionKey: String {
        return ExploreDatabaseSyncManager.schema5VersionKey(network: currentNetworkName)
    }

    private static func schema5VersionKey(network: String) -> String {
        return network == "mainnet" ? "kExploreDatabaseLastVersionV5_Mainnet" : "kExploreDatabaseLastVersionV5_Testnet"
    }

    /// An older build installed over this one reads schema 4 and takes every gift card for a
    /// US one. Without its version it finds the published schema 4 file newer and fetches it.
    static func forgetLegacyDatabaseVersions() {
        for key in legacyVersionKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    static let legacyVersionKeys = ["kExploreDatabaseLastVersion_Mainnet", "kExploreDatabaseLastVersion_Testnet"]

    static func legacyVersionKey(network: String) -> String {
        return legacyVersionKeys[network == "mainnet" ? 0 : 1]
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
