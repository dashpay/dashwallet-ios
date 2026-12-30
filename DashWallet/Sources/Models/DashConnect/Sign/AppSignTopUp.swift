import Foundation

/// A top-up of the identity that comes with a request it cannot pay for yet.
struct AppSignTopUp: Equatable {
    let source: ChainNetwork
    /// What leaves the balance it is paid from, fees of that balance's own
    /// transaction aside.
    let amountDuffs: UInt64

    /// Platform takes no smaller top-up: 0.0005 DASH.
    static let minimumCredits: UInt64 = 50_000_000

    /// Up to the next 0.0001 DASH: the figures that rest on an estimated fee
    /// show no more digits than they mean.
    static func roundedUp(_ credits: UInt64) -> UInt64 {
        let step: UInt64 = 10_000_000
        let rest = credits % step
        return rest == 0 ? credits : (credits - rest).addingClamped(step)
    }

    /// What the identity has to receive for a request it is `shortfall` short
    /// of: that, a small margin as its fee is an estimate, and at least
    /// Platform's minimum.
    static func netCredits(shortfall: UInt64, estimatedFee: UInt64) -> UInt64 {
        max(minimumCredits, shortfall.addingClamped(max(estimatedFee / 10, 5_000_000)))
    }

    /// The top-up from `source` that leaves `netCredits` on the identity. The
    /// top-up's own fee comes out of it, and what comes from the shielded
    /// balance keeps a reserve on the way (`IdentityTopUpViewModel`).
    init(from source: ChainNetwork, netCredits: UInt64) {
        self.source = source
        var credits = netCredits.addingClamped(IdentityTopUpViewModel.observedTopUpTransitionFeeCredits)
        if source == .shielded {
            credits = credits.addingClamped(PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits)
        }
        amountDuffs = Self.roundedUp(credits) / PlatformCreditsFormatter.creditsPerDuff
    }
}

/// A balance that can pay a top-up, and what is in it.
struct AppSignTopUpOption: Equatable, Identifiable {
    let topUp: AppSignTopUp
    let balanceDuffs: UInt64

    var id: ChainNetwork { topUp.source }
}

/// A top-up already made for a request that is not signed yet, or one whose
/// result is still not known after it was. Another one is never suggested then:
/// the balance may be read from a node that is behind.
enum AppSignEarlierTopUp: String, Codable, Equatable {
    /// Started, and not known to have failed: it may still arrive.
    case unconfirmed
    case arrived
}

enum AppSignTopUpOutcome: Equatable {
    case toppedUp
    /// It may have been sent, and its result is not known.
    case unconfirmed
    /// Nothing reached the identity, with what the user is told.
    case failed(String)
}

/// How a request compares with the balance of the identity that pays for it.
struct AppSignFunding: Equatable {
    let shortfallCredits: UInt64
    /// What a top-up has to leave on the identity.
    let topUpCredits: UInt64
    /// The balance does not even cover what the request spends. Otherwise it
    /// is short of the fee alone, which is an estimate.
    let isCertain: Bool
    /// The balances that can pay the whole top-up.
    var options: [AppSignTopUpOption]
}
