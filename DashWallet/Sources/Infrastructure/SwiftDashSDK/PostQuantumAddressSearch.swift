import Combine
import Foundation
import SwiftDashSDK

/// When to search for the bound wallet's own post-quantum Platform addresses, and how the last search ended.
///
/// One search is one `PlatformWalletManager.discoverP2pqkhAddresses` call. Which addresses it derives and how many
/// balance passes it runs is the SDK's to decide. Searches run one after another.
///
/// Owned by `PlatformAddressSyncCoordinator`, which binds one wallet at a time.
@MainActor
final class PostQuantumAddressSearch: ObservableObject {
    enum State: Equatable {
        /// Under way, or due once nothing pauses the search.
        case searching
        case ended(P2pqkhDiscovery)
        /// Failed, or ended from outside before it was done. `willRetry`: the next successful balance pass starts it
        /// once more.
        case failed(willRetry: Bool)
    }

    /// Searches one wallet. Cancelling the calling task stops the search before its next step.
    typealias Search = @MainActor (_ walletId: Data) async throws -> P2pqkhDiscovery

    /// nil while no wallet is bound.
    @Published private(set) var state: State?

    private let search: Search
    private var walletId: Data?
    /// The newest search, which first waits for the one before it.
    private var task: Task<Void, Never>?
    /// Names the search `state` speaks for. A stop, a pause and a newer search change it, so what an older one
    /// returns afterwards is dropped.
    private var current = 0
    private var hasRetried = false
    private var holds = 0
    private var isInBackground = false

    private var isPaused: Bool { isInBackground || holds > 0 }

    init(search: @escaping Search) {
        self.search = search
    }

    /// Whether the wallet may own credits its Platform balance does not show. False while a search is under way or
    /// will run again by itself.
    var mayMissCredits: Bool {
        switch state {
        case .ended(let discovery): return !discovery.showsEveryCredit
        case .failed(let willRetry): return !willRetry
        case .searching, nil: return false
        }
    }

    // MARK: - Searching

    /// Binds a wallet and searches it.
    func start(walletId: Data) {
        self.walletId = walletId
        hasRetried = false
        begin()
    }

    /// Starts a failed search once more. A pass that succeeded is the best sign the app gets that the network answers.
    func balancePassSucceeded() {
        guard state == .failed(willRetry: true) else { return }
        hasRetried = true
        begin()
    }

    private func begin() {
        guard let walletId else { return }
        state = .searching
        guard !isPaused else { return }
        let id = endCurrent()
        let previous = task
        task = Task { [search] in
            await previous?.value
            var discovery: P2pqkhDiscovery?
            // One stopped while it waited reads no recovery phrase.
            if !Task.isCancelled {
                do {
                    discovery = try await search(walletId)
                } catch {
                    DWLogger.log("🛰️ PLATFORM-ADDR post-quantum search failed: \(AppLogMessage.errorSummary(error))")
                }
            }
            finish(id, discovery)
        }
    }

    private func finish(_ id: Int, _ discovery: P2pqkhDiscovery?) {
        guard id == current else { return }
        guard let discovery else {
            state = .failed(willRetry: !hasRetried)
            return
        }
        DWLogger.log(
            "🛰️ PLATFORM-ADDR post-quantum search ended: \(discovery.end) derived=\(discovery.derived) "
                + "passes=\(discovery.passes) showsEveryCredit=\(discovery.showsEveryCredit)")
        switch discovery.end {
        case .stopped, .syncClosed:
            // Nothing here stopped it: the manager did, for a reset or a shutdown.
            state = .failed(willRetry: !hasRetried)
        case .complete, .networkWithoutAddressType, .unresolved, .passLimit, .notEnded:
            state = .ended(discovery)
        }
    }

    // MARK: - Stopping

    /// Unbinds the wallet and tells its search to stop. The search ends before its next step, which can take as long
    /// as one balance pass; `stopAndWait` waits for that.
    func stop() {
        walletId = nil
        state = nil
        endCurrent()
    }

    func stopAndWait() async {
        stop()
        await task?.value
    }

    /// Drops a wallet that was deleted.
    func forget(walletId: Data) {
        guard self.walletId == walletId else { return }
        stop()
    }

    @discardableResult
    private func endCurrent() -> Int {
        current += 1
        task?.cancel()
        return current
    }

    // MARK: - Pausing

    /// Runs `body` while no search runs, then starts the one it interrupted again. For
    /// `PlatformWalletManager.deleteWallet`, which the manager refuses while a search runs.
    func withSearchPaused<Result>(_ body: @MainActor () async throws -> Result) async rethrows -> Result {
        holds += 1
        defer {
            holds -= 1
            resume()
        }
        endCurrent()
        await task?.value
        return try await body()
    }

    /// Pauses the search while the app is in the background: the SDK holds the wallet's seed until a search ends.
    func setInBackground(_ inBackground: Bool) {
        guard isInBackground != inBackground else { return }
        isInBackground = inBackground
        if inBackground { endCurrent() } else { resume() }
    }

    private func resume() {
        guard !isPaused, state == .searching else { return }
        begin()
    }
}
