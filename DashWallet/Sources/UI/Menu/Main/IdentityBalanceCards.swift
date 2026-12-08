#if DASHPAY
import Combine
import DashUIKit
import SwiftUI

/// What the identity credits read answers: the identity it belongs to and its credits.
struct IdentityCreditsReading: Equatable {
    let identityId: Data
    let credits: UInt64
}

/// One card's value. `.unknown` and `.syncing` carry no amount: an unknown balance is never 0. `.syncingAmount` is
/// a balance held after a transfer: the expected amount, with Syncing.
enum IdentityBalanceCardValue: Equatable {
    case amount(duffs: UInt64)
    case syncingAmount(duffs: UInt64)
    case syncing
    case unknown

    /// The text shown instead of an amount; nil when there is an amount.
    var statusText: String? {
        switch self {
        case .amount:
            return nil
        case .syncing, .syncingAmount:
            return String(localized: "Syncing", comment: "Identity Shielded balance not read yet, or held")
        case .unknown:
            return String(localized: "Unknown", comment: "Identity balance could not be read; never shown as zero")
        }
    }
}

struct IdentityBalanceCardsState: Equatable {
    let credits: IdentityBalanceCardValue
    let shielded: IdentityBalanceCardValue
}

/// Maps the session store and the credits read to the two rows on More.
@MainActor
final class IdentityBalanceCardsViewModel: ObservableObject {
    static var creditsTitle: String {
        String(localized: "Identity credits", comment: "More: the active identity's credits balance")
    }

    static var shieldedTitle: String {
        String(localized: "Identity Shielded", comment: "More: the shielded account of the user's identity")
    }

    private let store: IdentityShieldedAccountStore
    private let credits: @MainActor () -> IdentityCreditsReading?
    private var cancellableBag = Set<AnyCancellable>()

    init(store: IdentityShieldedAccountStore, credits: @escaping @MainActor () -> IdentityCreditsReading?) {
        self.store = store
        self.credits = credits
        store.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellableBag)
    }

    /// Nil when the wallet has no active identity: the group is not shown.
    var cards: IdentityBalanceCardsState? {
        let shielded: IdentityBalanceCardValue
        switch store.state {
        case .noIdentity:
            return nil
        case .syncing:
            shielded = .syncing
        case .unknown:
            shielded = .unknown
        case .available(let amount):
            shielded = .amount(duffs: ShieldedActivityItem.duffs(fromCredits: amount))
        case .held(let expected):
            shielded = .syncingAmount(duffs: ShieldedActivityItem.duffs(fromCredits: expected))
        }
        return IdentityBalanceCardsState(credits: creditsValue(), shielded: shielded)
    }

    /// Only the active identity's own reading counts; any other is unknown.
    private func creditsValue() -> IdentityBalanceCardValue {
        guard let reading = credits(), reading.identityId == store.scope?.identityId else { return .unknown }
        return .amount(duffs: ShieldedActivityItem.duffs(fromCredits: reading.credits))
    }

    /// Re-renders after the credits read changed.
    func refresh() {
        objectWillChange.send()
    }

    /// The credits read in production: the current identity snapshot. A balance not read yet is nil.
    static func currentCredits() -> IdentityCreditsReading? {
        credits(from: DWCurrentUserIdentityInfo.shared.snapshotForReading)
    }

    /// A network-confirmed zero reads as zero; a balance not known yet is nil.
    static func credits(from snapshot: DWCurrentUserIdentityInfo.Snapshot) -> IdentityCreditsReading? {
        guard let identityId = snapshot.identityId, let credits = snapshot.shownCredits else { return nil }
        return IdentityCreditsReading(identityId: identityId, credits: credits)
    }
}

/// Observes the view model and draws the group, or nothing without an active identity.
struct IdentityBalanceCardsGroup: View {
    @ObservedObject var viewModel: IdentityBalanceCardsViewModel
    var top: CGFloat = 0
    var bottom: CGFloat = 0

    var body: some View {
        if let cards = viewModel.cards {
            IdentityBalanceCardsView(cards: cards)
                .padding(.top, top)
                .padding(.bottom, bottom)
                .padding(.horizontal, 20)
        }
    }
}

/// The active identity's credits and Identity Shielded rows on More.
struct IdentityBalanceCardsView: View {
    let cards: IdentityBalanceCardsState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            row(title: IdentityBalanceCardsViewModel.creditsTitle, value: cards.credits)
                .accessibilityIdentifier("more_identity_credits")
            row(title: IdentityBalanceCardsViewModel.shieldedTitle, value: cards.shielded)
                .accessibilityIdentifier("more_identity_shielded")
        }
        .modifier(MenuViewModifier())
    }

    private func row(title: String, value: IdentityBalanceCardValue) -> some View {
        DashUIKit.MenuItem(title: title, accessory: accessory(for: value))
    }

    private func accessory(for value: IdentityBalanceCardValue) -> DashUIKit.MenuItemAccessory {
        switch value {
        case .amount(let duffs):
            return .balance(dash: Int64(clamping: duffs))
        case .syncingAmount(let duffs):
            return .balance(dash: Int64(clamping: duffs), fiat: value.statusText)
        case .syncing, .unknown:
            return .text(value.statusText ?? "")
        }
    }
}

#if DEBUG
#Preview("Default") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(duffs: 2_934_567), shielded: .amount(duffs: 635_860)))
        .padding(20)
}

#Preview("Loading") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(duffs: 2_934_567), shielded: .syncing))
        .padding(20)
}

#Preview("Held, expected amount") {
    // A transfer holds Identity Shielded (AC-06, AC-17): its expected balance with Syncing.
    IdentityBalanceCardsView(cards: .init(credits: .amount(duffs: 2_934_567), shielded: .syncingAmount(duffs: 535_860)))
        .padding(20)
}

#Preview("Held, expected amount not known") {
    // A transfer holds Identity Shielded and no figure is known yet: Syncing, the earlier amount is not shown.
    IdentityBalanceCardsView(cards: .init(credits: .amount(duffs: 2_934_567), shielded: .syncing))
        .padding(20)
}

#Preview("Error") {
    IdentityBalanceCardsView(cards: .init(credits: .unknown, shielded: .unknown))
        .padding(20)
}

#Preview("Empty") {
    // A store without a scope is `noIdentity`: the group draws nothing.
    IdentityBalanceCardsGroup(viewModel: IdentityBalanceCardsViewModel(
        store: IdentityShieldedAccountStore(sdk: PreviewIdentityShieldedSDK()), credits: { nil }))
        .padding(20)
}

@MainActor
private final class PreviewIdentityShieldedSDK: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
}
#endif
#endif
