/// The home header uses available amounts independently of sync readiness.
struct HomeBalancePresentation {
    /// The private balance of the wallet's identity. It has no row of its own: the total says when it is missing.
    enum IdentityShieldedPart: Equatable {
        /// The wallet has no identity.
        case none
        case unknown
        case known(credits: UInt64)

        var duffs: UInt64? {
            guard case .known(let credits) = self else { return nil }
            return credits / 1_000
        }
    }

    let transparentDuffs: UInt64?
    let platformState: PlatformBalanceState
    let shieldedCredits: UInt64?
    /// Held by payments in progress: shown beside the Shielded balance, in no total.
    var shieldedHeldCredits: UInt64 = 0
    let showsPlatformBalance: Bool
    /// The wallet may own Platform credits that `platformState` does not count.
    var platformMayMissCredits = false
    var identityShielded: IdentityShieldedPart = .none

    var platformDuffs: UInt64? { platformState.credits.map { $0 / 1_000 } }
    var shieldedDuffs: UInt64? { shieldedCredits.map { $0 / 1_000 } }
    var shieldedHeldText: String? { ShieldedHeldAmount.text(heldCredits: shieldedHeldCredits) }
    /// Only beside an amount: a balance that is not known says so itself.
    var platformNoteText: String? {
        guard platformMayMissCredits, platformDuffs != nil else { return nil }
        return String(localized: "This balance may be missing credits",
            comment: "Home › balance: note under the Platform balance when the search for the wallet's addresses did not finish, so the wallet may own more than the amount shows. Credits = the unit of Dash Platform balances.")
    }
    var isPartial: Bool {
        transparentDuffs == nil || shieldedDuffs == nil
            || (showsPlatformBalance && platformDuffs == nil)
            || identityShielded == .unknown
    }
    /// Wait for Core even if Platform or shielded restores first or survives
    /// a runtime restart. Their amounts cannot establish the transparent balance.
    /// Once Core is known, the total includes the other known, visible amounts.
    var totalDuffs: UInt64? {
        guard let transparentDuffs else { return nil }
        return transparentDuffs + (shieldedDuffs ?? 0)
            + (showsPlatformBalance ? (platformDuffs ?? 0) : 0)
            + (identityShielded.duffs ?? 0)
    }
}

extension HomeBalancePresentation.IdentityShieldedPart {
    init(_ state: IdentityShieldedState) {
        switch state {
        case .noIdentity: self = .none
        case .available(let credits): self = .known(credits: credits)
        case .unresolved, .unknown, .syncing: self = .unknown
        }
    }
}
