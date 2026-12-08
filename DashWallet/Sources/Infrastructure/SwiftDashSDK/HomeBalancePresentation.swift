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

    init(
        transparentDuffs: UInt64?, platformState: PlatformBalanceState, shieldedCredits: UInt64?,
        showsPlatformBalance: Bool, isShieldedHeld: Bool = false, shieldedExpectedCredits: UInt64? = nil
    ) {
        self.transparentDuffs = transparentDuffs
        self.platformState = platformState
        self.shieldedCredits = shieldedCredits
        self.showsPlatformBalance = showsPlatformBalance
        self.isShieldedHeld = isShieldedHeld
        self.shieldedExpectedCredits = shieldedExpectedCredits
    }

    /// Home's balances with Shielded's held state and expected balance from `holds`, the one hold read.
    init(
        transparentDuffs: UInt64?, platformState: PlatformBalanceState, shieldedCredits: UInt64?,
        showsPlatformBalance: Bool, holds: ShieldedHoldState
    ) {
        self.init(
            transparentDuffs: transparentDuffs, platformState: platformState, shieldedCredits: shieldedCredits,
            showsPlatformBalance: showsPlatformBalance, isShieldedHeld: holds.isHeld(0),
            shieldedExpectedCredits: holds.expectedCredits(of: 0, read: shieldedCredits))
    }

    var shieldedRowDuffs: UInt64? { isShieldedHeld ? heldShieldedDuffs : shieldedDuffs }
    private var heldShieldedDuffs: UInt64? { shieldedExpectedCredits.map { $0 / 1_000 } }

    func isShieldedRowSyncing(scanning: Bool) -> Bool { scanning || isShieldedHeld }

    /// While Shielded is held the total carries the syncing marker: it includes Shielded's expected balance, or is
    /// not shown when that is not known. It still waits for the transparent
    /// balance first.
    var isTotalSyncing: Bool { transparentDuffs != nil && isShieldedHeld }

    var platformDuffs: UInt64? { platformState.credits.map { $0 / 1_000 } }
    var shieldedDuffs: UInt64? { shieldedCredits.map { $0 / 1_000 } }
    var isPartial: Bool {
        transparentDuffs == nil || shieldedDuffs == nil
            || (showsPlatformBalance && platformDuffs == nil)
    }
    /// Wait for Core even if Platform or shielded restores first or survives
    /// a runtime restart. Their amounts cannot establish the transparent balance.
    /// Once Core is known, the total includes the other known, visible amounts; while Shielded is held, its
    /// expected balance, and none when that is not known.
    var totalDuffs: UInt64? {
        guard let transparentDuffs else { return nil }
        let shielded: UInt64
        if isShieldedHeld {
            guard let heldShieldedDuffs else { return nil }
            shielded = heldShieldedDuffs
        } else {
            shielded = shieldedDuffs ?? 0
        }
        return transparentDuffs + shielded + (showsPlatformBalance ? (platformDuffs ?? 0) : 0)
    }
}
