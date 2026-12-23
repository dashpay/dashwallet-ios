/// The home header uses available amounts independently of sync readiness.
struct HomeBalancePresentation {
    let transparentDuffs: UInt64?
    let platformState: PlatformBalanceState
    let shieldedCredits: UInt64?
    let showsPlatformBalance: Bool
    /// A transfer holds Shielded (the sync owner's published hold, AC-17): its row shows the syncing marker and the
    /// expected balance (`shieldedExpectedCredits`), or no amount when that is not known.
    var isShieldedHeld = false
    /// While held, Shielded's balance once the transfer's own outputs are found (`ShieldedHoldState.expectedCredits`).
    var shieldedExpectedCredits: UInt64?
    /// The active identity's Identity Shielded balance. It has no row on Home and counts only in the total.
    var identityShielded: IdentityShieldedState = .noIdentity

    init(
        transparentDuffs: UInt64?, platformState: PlatformBalanceState, shieldedCredits: UInt64?,
        showsPlatformBalance: Bool, isShieldedHeld: Bool = false, shieldedExpectedCredits: UInt64? = nil,
        identityShielded: IdentityShieldedState = .noIdentity
    ) {
        self.transparentDuffs = transparentDuffs
        self.platformState = platformState
        self.shieldedCredits = shieldedCredits
        self.showsPlatformBalance = showsPlatformBalance
        self.isShieldedHeld = isShieldedHeld
        self.shieldedExpectedCredits = shieldedExpectedCredits
        self.identityShielded = identityShielded
    }

    /// Home's balances with Shielded's held state and expected balance from `holds`, the one hold read; Identity
    /// Shielded's hold comes with its store's state, which follows the same read.
    init(
        transparentDuffs: UInt64?, platformState: PlatformBalanceState, shieldedCredits: UInt64?,
        showsPlatformBalance: Bool, holds: ShieldedHoldState, identityShielded: IdentityShieldedState = .noIdentity
    ) {
        self.init(
            transparentDuffs: transparentDuffs, platformState: platformState, shieldedCredits: shieldedCredits,
            showsPlatformBalance: showsPlatformBalance, isShieldedHeld: holds.isHeld(0),
            shieldedExpectedCredits: holds.expectedCredits(of: 0, read: shieldedCredits),
            identityShielded: identityShielded)
    }

    var shieldedRowDuffs: UInt64? { isShieldedHeld ? heldShieldedDuffs : shieldedDuffs }
    private var heldShieldedDuffs: UInt64? { shieldedExpectedCredits.map { $0 / 1_000 } }

    func isShieldedRowSyncing(scanning: Bool) -> Bool { scanning || isShieldedHeld }

    /// While Shielded or Identity Shielded is held the total carries the syncing marker: it includes the held
    /// balance's expected figure, or is not shown when that is not known. It still waits for the transparent
    /// balance first.
    var isTotalSyncing: Bool { transparentDuffs != nil && (isShieldedHeld || isIdentityShieldedHeldInTotal) }

    var platformDuffs: UInt64? { platformState.credits.map { $0 / 1_000 } }
    var shieldedDuffs: UInt64? { shieldedCredits.map { $0 / 1_000 } }

    /// A transfer holds the identity's account.
    private var isIdentityShieldedHeldInTotal: Bool {
        switch identityShielded {
        case .held: return true
        case .unresolved, .noIdentity, .syncing, .unknown, .available: return false
        }
    }

    /// What Identity Shielded adds to the total: its balance, or while held its expected balance; nil while held
    /// without an expected balance; nothing without an identity, before that is decided, or while not read yet.
    private var identityShieldedDuffs: UInt64? {
        switch identityShielded {
        case .held(let expected): return expected.map { $0 / 1_000 }
        case .available(let credits): return credits / 1_000
        case .unresolved, .noIdentity, .syncing, .unknown: return 0
        }
    }

    /// Identity Shielded not read yet, or not known to exist yet, leaves the total partial.
    private var isIdentityShieldedUnread: Bool {
        switch identityShielded {
        case .unresolved, .syncing, .unknown: return true
        case .noIdentity, .available, .held: return false
        }
    }

    var isPartial: Bool {
        transparentDuffs == nil || shieldedDuffs == nil
            || (showsPlatformBalance && platformDuffs == nil) || isIdentityShieldedUnread
    }
    /// Wait for Core even if Platform or shielded restores first or survives
    /// a runtime restart. Their amounts cannot establish the transparent balance.
    /// Once Core is known, the total includes the other known, visible amounts and Identity Shielded; while Shielded
    /// or Identity Shielded is held, its expected balance, and none when that is not known.
    var totalDuffs: UInt64? {
        guard let transparentDuffs else { return nil }
        let shielded: UInt64
        if isShieldedHeld {
            guard let heldShieldedDuffs else { return nil }
            shielded = heldShieldedDuffs
        } else {
            shielded = shieldedDuffs ?? 0
        }
        guard let identityShieldedDuffs else { return nil }
        return transparentDuffs + shielded + (showsPlatformBalance ? (platformDuffs ?? 0) : 0) + identityShieldedDuffs
    }
}
