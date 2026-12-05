/// The home header uses available amounts independently of sync readiness.
struct HomeBalancePresentation {
    let transparentDuffs: UInt64?
    let platformState: PlatformBalanceState
    let shieldedCredits: UInt64?
    let showsPlatformBalance: Bool
    /// A transfer holds Shielded (the sync owner's published hold, AC-17): its row shows the syncing marker and no
    /// amount, the one read before included.
    var isShieldedHeld = false

    var shieldedRowDuffs: UInt64? { isShieldedHeld ? nil : shieldedDuffs }

    func isShieldedRowSyncing(scanning: Bool) -> Bool { scanning || isShieldedHeld }

    /// The total is not shown while Shielded is held: no displayed total includes a held balance (owner,
    /// 2026-12-05). It still waits for the transparent balance first.
    var isTotalSyncing: Bool { transparentDuffs != nil && isShieldedHeld }

    var platformDuffs: UInt64? { platformState.credits.map { $0 / 1_000 } }
    var shieldedDuffs: UInt64? { shieldedCredits.map { $0 / 1_000 } }
    var isPartial: Bool {
        transparentDuffs == nil || shieldedDuffs == nil
            || (showsPlatformBalance && platformDuffs == nil)
    }
    /// Wait for Core even if Platform or shielded restores first or survives
    /// a runtime restart. Their amounts cannot establish the transparent balance.
    /// Once Core is known, the total includes the other known, visible amounts; none while Shielded is held.
    var totalDuffs: UInt64? {
        guard let transparentDuffs, !isShieldedHeld else { return nil }
        return transparentDuffs + (shieldedDuffs ?? 0)
            + (showsPlatformBalance ? (platformDuffs ?? 0) : 0)
    }
}
