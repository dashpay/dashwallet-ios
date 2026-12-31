import Combine
import Foundation

/// A locally restored amount has the same reservation-aware semantics as a
/// refreshed amount, but does not claim that the current chain tip was read.
public enum ShieldedBalanceState: Equatable, Sendable {
    case unavailable
    case restored(UInt64)
    case refreshed(UInt64)

    public var credits: UInt64? {
        switch self {
        case .unavailable: return nil
        case .restored(let credits), .refreshed(let credits): return credits
        }
    }

    public var isAvailable: Bool { credits != nil }

    var cached: Self {
        credits.map(Self.restored) ?? .unavailable
    }
}

/// One reading of the wallet's Shielded funds: what it can spend, and what
/// payments that are not settled yet hold. The two amounts are shown together
/// only from the same reading; mixed, a payment's notes would count twice.
struct ShieldedBalanceReading: Equatable, Sendable {
    let state: ShieldedBalanceState
    let heldCredits: UInt64

    static let unavailable = Self(state: .unavailable, heldCredits: 0)

    /// Compares two readings; a balance shown to the user never adds the two.
    var totalCredits: UInt64 { (state.credits ?? 0) + heldCredits }

    static func restored(_ credits: UInt64, held: UInt64 = 0) -> Self {
        Self(state: .restored(credits), heldCredits: held)
    }

    static func refreshed(_ credits: UInt64, held: UInt64 = 0) -> Self {
        Self(state: .refreshed(credits), heldCredits: held)
    }

    /// What to show after a sync pass found `syncedCredits`. `pushed` is the
    /// SDK's latest reading of both amounts, delivered apart from the pass: it
    /// may be newer (a payment took notes since) or not here yet, and then its
    /// own delivery follows. The pass decides only between funds and none.
    static func afterSync(syncedCredits: UInt64, pushed: Self?) -> Self {
        guard let pushed, let pushedCredits = pushed.state.credits else { return .refreshed(syncedCredits) }
        if syncedCredits == 0 {
            return .refreshed(0, held: pushedCredits == 0 ? pushed.heldCredits : 0)
        }
        let isPushedEmpty = pushedCredits == 0 && pushed.heldCredits == 0
        return isPushedEmpty ? .refreshed(syncedCredits) : pushed
    }
}

/// Owns the display snapshot across manager retries. Loading is injected so
/// ordering, cancellation and wallet isolation can be tested without the FFI.
@MainActor
final class ShieldedBalanceController: ObservableObject {
    struct Scope: Equatable {
        let walletId: Data
        let network: String
    }

    @Published private(set) var state: ShieldedBalanceState = .unavailable
    /// Credits payments that are not settled yet hold, of the same reading as
    /// `state` and never part of it.
    @Published private(set) var heldCredits: UInt64 = 0
    @Published private(set) var lastError: String?
    @Published private(set) var syncStartError: String?
    private(set) var isPrepared = false
    /// Native binding can succeed even when a local balance read times out.
    private(set) var isBound = false
    private var scope: Scope?
    private var owner: ObjectIdentifier?
    private var generation: UInt64 = 0
    private var revision: UInt64 = 0
    private var restoration: Task<Void, Never>?

    func restore(
        scope nextScope: Scope,
        owner nextOwner: ObjectIdentifier,
        bind: @escaping @MainActor () throws -> Void = {},
        load: @escaping @MainActor () async throws -> ShieldedBalanceReading
    ) async {
        if scope == nextScope, owner == nextOwner {
            if let restoration {
                await restoration.value
                return
            }
            if isPrepared { return }
        } else {
            detach()
            if scope != nextScope {
                show(.unavailable)
                lastError = nil
            }
            scope = nextScope
            owner = nextOwner
        }

        generation &+= 1
        let expectedGeneration = generation
        let expectedRevision = revision
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let self, self.generation == expectedGeneration else { return }
                if !self.isBound {
                    try bind()
                    self.isBound = true
                }
                let loaded = try await load()
                guard !Task.isCancelled,
                      self.generation == expectedGeneration else { return }
                self.isPrepared = true
                self.lastError = nil
                // A sync result delivered during the disk read is newer.
                if self.revision == expectedRevision { self.show(loaded) }
            } catch is CancellationError {
                // Detach invalidates this read; the destination owns display.
            } catch {
                guard let self, !Task.isCancelled,
                      self.generation == expectedGeneration else { return }
                self.lastError = error.localizedDescription
            }
        }
        restoration = task
        await task.value
        if generation == expectedGeneration { restoration = nil }
    }

    /// The app can deliver two successful binds during launch. Retry only the
    /// snapshot read when its delivery crossed a bind, before starting SPV;
    /// configuration and binding themselves must not be repeated here.
    static func readLocalSnapshot<Value>(
        load: @MainActor () async throws -> Value,
        isBindingChange: (Error) -> Bool
    ) async throws -> Value {
        var remainingBindRetries = 2
        while true {
            try Task.checkCancellation()
            do {
                return try await load()
            } catch {
                try Task.checkCancellation()
                guard !(error is CancellationError), remainingBindRetries > 0,
                      isBindingChange(error) else { throw error }
                remainingBindRetries -= 1
            }
        }
    }

    func accept(_ reading: ShieldedBalanceReading) {
        revision &+= 1
        show(reading)
    }

    /// A reading the SDK pushed between sync passes. When a payment settles,
    /// its notes leave the reading before the change they return is found, so a
    /// reading with less in it than shown, held amounts included, is left to
    /// the next pass. Until then the amount stays shown as held.
    func acceptPushed(_ reading: ShieldedBalanceReading) {
        guard reading.totalCredits >= shownReading.totalCredits else { return }
        accept(reading)
    }

    /// Whether the reading shown has anything in it, held amounts included.
    var holdsFunds: Bool { shownReading.totalCredits > 0 }

    private var shownReading: ShieldedBalanceReading {
        ShieldedBalanceReading(state: state, heldCredits: heldCredits)
    }

    private func show(_ reading: ShieldedBalanceReading) {
        heldCredits = reading.heldCredits
        state = reading.state
    }

    func recordSyncStartFailure(_ message: String) {
        syncStartError = message
    }

    func recordSyncStarted() {
        syncStartError = nil
    }

    func markStale() {
        state = state.cached
    }

    /// A manager retry preserves the selected wallet's amount and failure reason.
    func detach() {
        generation &+= 1
        restoration?.cancel()
        restoration = nil
        owner = nil
        isPrepared = false
        isBound = false
        syncStartError = nil
        markStale()
    }

    func invalidateUnless(scope selectedScope: Scope?) {
        if scope != selectedScope { clear() }
    }

    func clear() {
        detach()
        scope = nil
        lastError = nil
        show(.unavailable)
    }
}
