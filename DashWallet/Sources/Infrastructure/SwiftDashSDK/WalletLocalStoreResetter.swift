//
//  WalletLocalStoreResetter.swift
//  DashWallet
//

import Foundation

private let logger = AppLogger(category: "swift-sdk-migration.store-reset")

/// The three per-scope store roots under the app's Documents directory. Every
/// store path the host, the SPV coordinator and the devnet scope enumeration
/// build starts from one of these; the local-store reset deletes their
/// children. Foundation-only so the wallet-preparation harness can compile it.
struct WalletLocalStoreRoots: Equatable, Sendable {
    /// `Documents/SwiftDashSDK/Platform/<scope>/DashModel.sqlite` (+ `-wal`,
    /// `-shm`, and the SDK's `DashModel.sqlite.legacy-v2-backups/` directory).
    let platform: URL
    /// `Documents/SwiftDashSDK/Shielded/<scope>/commitment-tree.sqlite`.
    let shielded: URL
    /// `Documents/SPV/<scope>/` — dash-spv headers, filters and chain state.
    let spv: URL
    /// `Documents/SwiftDashSDK/ResetIntents/<scope>.coinjoin-rescan` — the
    /// reset's durable per-scope intent, outside every deleted directory.
    let resetIntents: URL
    /// `Documents/SwiftDashSDK/ChainStoreRebuilds/<scope>/<wallet id>` — the
    /// pending import rebuilds (see `SPVChainStoreRebuild`), outside every
    /// deleted directory.
    let chainStoreRebuilds: URL
    /// `Documents/SwiftDashSDK/CreditSendRemovals/<scope>/<wallet id>` — the History ledger's pending wallet
    /// removals (see `CreditSendRemovalMarkers`), outside every deleted directory.
    let creditSendRemovals: URL

    init(documents: URL) {
        let sdk = documents.appendingPathComponent("SwiftDashSDK", isDirectory: true)
        platform = sdk.appendingPathComponent("Platform", isDirectory: true)
        shielded = sdk.appendingPathComponent("Shielded", isDirectory: true)
        spv = documents.appendingPathComponent("SPV", isDirectory: true)
        resetIntents = sdk.appendingPathComponent("ResetIntents", isDirectory: true)
        chainStoreRebuilds = sdk.appendingPathComponent("ChainStoreRebuilds", isDirectory: true)
        creditSendRemovals = sdk.appendingPathComponent("CreditSendRemovals", isDirectory: true)
    }

    /// The roots under the user's Documents directory (created if missing,
    /// like every store path builder did before; the roots themselves are
    /// not created here).
    static func inDocuments(fileManager: FileManager = .default) throws -> WalletLocalStoreRoots {
        let documents = try fileManager.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true)
        return WalletLocalStoreRoots(documents: documents)
    }

    /// SPV must disappear before wallet rows so the next open re-anchors at
    /// their birth height. Platform must disappear before Shielded so no
    /// saved scan watermark can outlive its commitment tree. An interruption
    /// leaves either the old rows and tree together, or no rows: the latter
    /// rescans from index zero, also supported with an existing shared tree
    /// (the SDK's `clearShielded` contract).
    var orderedForDeletion: [(label: String, url: URL)] {
        [(Self.spvLabel, spv), (Self.platformLabel, platform), (Self.shieldedLabel, shielded)]
    }

    /// Root labels as `WalletLocalStoreResetReport.Removed.root` reports them.
    static let spvLabel = "SPV"
    static let platformLabel = "Platform"
    static let shieldedLabel = "Shielded"
}

/// What a local-store reset removed, for logging and tests.
struct WalletLocalStoreResetReport: Equatable, Sendable {
    struct Removed: Equatable, Sendable {
        /// `SPV`, `Shielded` or `Platform`.
        let root: String
        /// The scope directory name, e.g. `mainnet` or `devnet-moutai`.
        let scope: String
    }

    let removed: [Removed]

    /// Distinct scopes touched, sorted.
    var scopes: [String] {
        Array(Set(removed.map(\.scope))).sorted()
    }
}

enum WalletLocalStoreResetError: Error, Equatable {
    /// Native storage workers can outlive shutdown, including workers that
    /// do not retain a SwiftData container. A fresh process is required.
    case restartRequired
    /// A stopped SDK worker or another reader still owns a store. Nothing
    /// may be unlinked until those owners release their containers.
    case storesStillInUse
    /// Listing a root failed before any directory was removed.
    case enumerationFailed(root: String, code: String)
    /// The per-scope rescan intent could not be written. Nothing was removed:
    /// without the intent, an interrupted removal could lose committed
    /// CoinJoin data while the wallet rows survive, and nothing would re-arm
    /// the wide scan.
    case intentNotPersisted(code: String)
    /// `removeItem` failed at `root/scope`. Entries before it are gone;
    /// nothing after it was touched. The failed entry itself may be partly
    /// removed — directory removal is not atomic — so a store file can be
    /// missing from a directory that still exists. `code` is `domain:code` only —
    /// Cocoa file errors carry paths in their userInfo, and those never reach
    /// the diagnostic logs.
    case removalFailed(root: String, scope: String, code: String)
}

/// An empty marker file that must reach stable storage before the change it
/// announces: the file, then the directory entries that name it.
enum DurableMarkerFile {
    /// Write an empty file at `url` atomically and flush it. An existing
    /// file is replaced.
    static func write(at url: URL) throws {
        try Data().write(to: url, options: .atomic)
        try flushToStableStorage(url)
    }

    /// Flush `directory` and each parent up to and including `root`, which
    /// must be `directory` itself or one of its ancestors.
    static func flushDirectories(from directory: URL, through root: URL) throws {
        let rootPath = root.standardizedFileURL.path
        var current = directory.standardizedFileURL
        while true {
            try flushToStableStorage(current)
            let parent = current.deletingLastPathComponent()
            if current.path == rootPath || parent.path == current.path { return }
            current = parent
        }
    }

    /// `F_FULLFSYNC` on the file or directory, through the barrier shared
    /// with the Core drain marker store.
    static func flushToStableStorage(_ url: URL) throws {
        try DurableFileStorage.flush(url)
    }
}

/// The reset's durable intent, one marker file per scope that had wallet
/// rows, written before the first removal and kept outside every deleted
/// directory. Directory removal is not atomic: an interruption can unlink
/// `DashModel.sqlite-wal` — with the newest committed deep CoinJoin UTXOs —
/// while the main database and its wallet rows survive, so neither an empty
/// store nor a recovery marker signals the loss. `CoinJoinRecovery` treats a
/// pending intent as "wide scan required" regardless of its completion flag,
/// and finishes the intent only when that scope's wide scan completes; a
/// successful reset leaves the intents in place for exactly that purpose.
/// The host also treats a pending intent as "reconcile the keychain against
/// the wallet rows": the same WAL loss can take a newer wallet's rows while an
/// older wallet survives in the main database.
struct WalletLocalStoreResetIntent: Sendable {
    let directory: URL

    private func marker(for scope: String) -> URL {
        directory.appendingPathComponent("\(scope).coinjoin-rescan", isDirectory: false)
    }

    /// Atomic per-scope files, so a kill mid-way leaves some scopes marked
    /// and none half-written — then flushed to stable storage along with the
    /// directory entries that name them. The removals that follow must not
    /// be able to reach disk ahead of the intent after a power loss.
    func record(scopes: some Sequence<String>, fileManager: FileManager = .default) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        for scope in scopes {
            try DurableMarkerFile.write(at: marker(for: scope))
        }
        try DurableMarkerFile.flushDirectories(from: directory, through: directory.deletingLastPathComponent())
    }

    func isPending(scope: String, fileManager: FileManager = .default) -> Bool {
        fileManager.fileExists(atPath: marker(for: scope).path)
    }

    func finish(scope: String, fileManager: FileManager = .default) throws {
        do {
            try fileManager.removeItem(at: marker(for: scope))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return
        }
    }
}

/// When the wide CoinJoin recovery scan — and with it a pending reset intent
/// — may be called complete. Two independent conditions, both testable
/// without the SDK:
///
/// 1. Network completion. dash-spv reports `Synced` only while every
///    sub-manager is simultaneously synced, a transient window a ~1 Hz poll
///    can miss; its steady state is `WaitForEvents` at completed progress,
///    the same reading `SyncingActivityMonitor` maps to `syncDone`.
/// 2. Durable persistence. Progress is read from the sync loop, while the
///    recovered rows are committed by a separate persister worker; a
///    rejected batch freezes a wallet's durable checkpoint. The scan counts
///    as persisted only once every widened and rewound wallet's persisted
///    checkpoint has reached the tip the scan completed at.
enum CoinJoinRescanCompletion {
    static let completedProgress = 0.999

    static func networkScanComplete(synced: Bool, waitingForEvents: Bool, progress: Double) -> Bool {
        synced || (waitingForEvents && progress >= completedProgress)
    }

    /// `persistedCheckpoints` carries one entry per wallet that was widened
    /// and rewound; a wallet without a readable row is `nil` and blocks
    /// completion, as does an unknown tip.
    static func durablyPersisted(scannedTip: UInt32, persistedCheckpoints: [UInt32?]) -> Bool {
        guard scannedTip > 0, !persistedCheckpoints.isEmpty else { return false }
        return persistedCheckpoints.allSatisfy { ($0 ?? 0) >= scannedTip }
    }
}

/// Rust retains its Swift persistence callback context until its last worker
/// exits, even when `shutdown()` has already returned success. That context
/// strongly owns the ModelContainer. Track every container weakly, including
/// opens later rejected by cache invalidation, so reset can prove those
/// owners are gone without extending their lifetime itself.
@MainActor
final class WalletLocalStoreLifetimeBarrier {
    private final class Entry {
        weak var value: AnyObject?
        init(_ value: AnyObject) { self.value = value }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    func track(_ container: AnyObject) {
        entries = entries.filter { $0.value.value != nil }
        entries[ObjectIdentifier(container)] = Entry(container)
    }

    /// Admission must remain suspended for the entire wait and deletion.
    /// If a worker cannot stop, keep the files and let the user relaunch.
    func waitForRelease(timeout: Duration = .seconds(5)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while entries.values.contains(where: { $0.value != nil }) {
            try Task.checkCancellation()
            guard clock.now < deadline else { throw WalletLocalStoreResetError.storesStillInUse }
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(50))))
        }
        entries.removeAll()
    }
}

/// A partially recreated store already contains wallet rows, so the ordinary
/// "no wallets" fallback alone cannot resume recovery. Keep a per-store
/// marker until every eligible keychain wallet has been recreated. This also
/// covers an app termination between creating the first and last wallet.
/// The atomic marker lives beside the SQLite store; unlike UserDefaults it
/// is written before the first wallet creation rather than flushed later.
struct WalletLocalStoreRecovery {
    let directory: URL
    private var marker: URL { directory.appendingPathComponent("wallet-recovery.pending") }

    func isPending() throws -> Bool {
        do {
            _ = try Data(contentsOf: marker)
            return true
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && error.code == NSFileReadNoSuchFileError {
            return false
        }
    }

    func begin() throws { try Data().write(to: marker, options: .atomic) }

    func finish() throws {
        do {
            try FileManager.default.removeItem(at: marker)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
            return
        }
    }
}

/// Seam for the runtime's reset-and-rescan operation: production deletes the
/// real roots, tests substitute a recorder.
protocol WalletLocalStoreResetting: Sendable {
    /// Delete every per-scope store directory under the three roots, off the
    /// main thread. Stops at the first failure and throws
    /// `WalletLocalStoreResetError`; a re-run after a failure continues where
    /// it stopped because removed entries no longer exist.
    func resetAllScopes() async throws -> WalletLocalStoreResetReport
}

/// Deletes the children of the three store roots — every network and devnet
/// scope present on disk — leaving the roots in place. The next wallet start
/// recreates whichever scope directories it needs. Keychain mnemonics and
/// UserDefaults are not touched here; the runtime operation owns the state
/// that must go with the stores.
struct WalletLocalStoreResetter: WalletLocalStoreResetting {
    let roots: WalletLocalStoreRoots
    /// Built inside the detached task because `FileManager` is not Sendable;
    /// tests inject a subclass whose `removeItem(at:)` fails for one scope.
    let makeFileManager: @Sendable () -> FileManager

    init(roots: WalletLocalStoreRoots,
         makeFileManager: @escaping @Sendable () -> FileManager = { FileManager() }) {
        self.roots = roots
        self.makeFileManager = makeFileManager
    }

    func resetAllScopes() async throws -> WalletLocalStoreResetReport {
        let roots = self.roots
        let makeFileManager = self.makeFileManager
        return try await Task.detached(priority: .userInitiated) {
            try Self.removeEveryScope(under: roots, fileManager: makeFileManager())
        }.value
    }

    /// Synchronous body of `resetAllScopes`, separated so the ordering rules
    /// are testable without the detached task.
    static func removeEveryScope(
        under roots: WalletLocalStoreRoots,
        fileManager: FileManager
    ) throws -> WalletLocalStoreResetReport {
        let ordered = roots.orderedForDeletion
        var scopes = Set<String>()
        var walletScopes: [String] = []
        for (label, root) in ordered {
            do {
                let names = try childNames(of: root, fileManager: fileManager)
                scopes.formUnion(names)
                if label == WalletLocalStoreRoots.platformLabel { walletScopes = names }
            } catch {
                throw WalletLocalStoreResetError.enumerationFailed(
                    root: label,
                    code: WalletPreparationFailure(error: error).codes.joined(separator: ","))
            }
        }

        // Durable intent first: every scope with wallet rows gets its rescan
        // marker before any of its files can disappear.
        do {
            try WalletLocalStoreResetIntent(directory: roots.resetIntents)
                .record(scopes: walletScopes, fileManager: fileManager)
        } catch {
            let code = WalletPreparationFailure(error: error).codes.joined(separator: ",")
            logger.error("🧹 STORE-RESET FAILED recording rescan intent code=\(code, privacy: .public)")
            throw WalletLocalStoreResetError.intentNotPersisted(code: code)
        }

        var removed: [WalletLocalStoreResetReport.Removed] = []
        for scope in scopes.sorted() {
            for (label, root) in ordered {
                let url = root.appendingPathComponent(scope)
                do {
                    try fileManager.removeItem(at: url)
                } catch let error as NSError where error.domain == NSCocoaErrorDomain
                    && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) {
                    continue
                } catch {
                    let code = WalletPreparationFailure(error: error).codes.joined(separator: ",")
                    logger.error("🧹 STORE-RESET FAILED at \(label, privacy: .public)/\(scope, privacy: .public) code=\(code, privacy: .public) removedBefore=\(removed.count)")
                    throw WalletLocalStoreResetError.removalFailed(root: label, scope: scope, code: code)
                }
                removed.append(.init(root: label, scope: scope))
                DWLogger.log("🧹 STORE-RESET removed \(label)/\(scope)")
            }
        }

        let report = WalletLocalStoreResetReport(removed: removed)
        DWLogger.log("🧹 STORE-RESET files removed scopes=\(report.scopes.joined(separator: ",")) removed=\(removed.count)")
        return report
    }

    /// Every entry directly under `root`, hidden ones included. Only a missing
    /// root is empty; permission and I/O errors must stop the reset.
    private static func childNames(of root: URL, fileManager: FileManager) throws -> [String] {
        do {
            return try fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: []).map(\.lastPathComponent)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return []
        }
    }
}
