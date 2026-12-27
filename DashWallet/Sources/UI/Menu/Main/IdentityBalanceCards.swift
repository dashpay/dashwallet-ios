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
/// a balance held after a transfer: the expected amount, with Syncing. `.hidden` is a known amount the user chose
/// not to show (Autohide Balance).
enum IdentityBalanceCardValue: Equatable {
    /// The balance in credits, the SDK's own unit: a balance below one duff is not rounded to 0.
    case amount(credits: UInt64)
    case syncingAmount(credits: UInt64)
    case hidden
    case syncing
    case unknown

    /// The text shown instead of an amount; nil when there is an amount.
    var statusText: String? {
        switch self {
        case .amount:
            return nil
        case .hidden:
            // The concealed amount Send and Home's other balance surfaces show.
            return "***********"
        case .syncing, .syncingAmount:
            return String(localized: "Syncing (More identity row)", defaultValue: "Syncing",
                          comment: "More: an identity balance row whose balance is not read yet in this session, or is held by a transfer")
        case .unknown:
            return String(localized: "Unknown (More identity row)", defaultValue: "Unknown",
                          comment: "More: an identity balance row whose balance could not be read; never shown as zero")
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
        String(localized: "Identity credits (More row)", defaultValue: "Identity credits",
               comment: "More: the title of the active identity's credits balance row")
    }

    static var shieldedTitle: String {
        String(localized: "Identity Shielded", comment: "More: the shielded account of the user's identity")
    }

    private let store: IdentityShieldedAccountStore
    private let credits: @MainActor () -> IdentityCreditsReading?
    /// Whether the user's Autohide Balance setting hides balances right now.
    private let isBalanceHidden: @MainActor () -> Bool
    private var cancellableBag = Set<AnyCancellable>()

    init(store: IdentityShieldedAccountStore,
         credits: @escaping @MainActor () -> IdentityCreditsReading?,
         isBalanceHidden: @escaping @MainActor () -> Bool = { DWGlobalOptions.sharedInstance().balanceHidden }) {
        self.store = store
        self.credits = credits
        self.isBalanceHidden = isBalanceHidden
        store.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellableBag)
        // The setting is stored in the user defaults: a change made on another screen, or while the app was away,
        // redraws the rows.
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellableBag)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .map { _ in MainActor.assumeIsolated { isBalanceHidden() } }
            .prepend(isBalanceHidden())
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellableBag)
    }

    /// Nil when the wallet has no active identity: the group is not shown.
    var cards: IdentityBalanceCardsState? {
        let shielded: IdentityBalanceCardValue
        switch store.state {
        case .unresolved, .noIdentity:
            return nil
        case .syncing:
            shielded = .syncing
        case .unknown:
            shielded = .unknown
        case .available(let amount):
            shielded = .amount(credits: amount)
        case .held(let expected):
            shielded = expected.map { .syncingAmount(credits: $0) } ?? .syncing
        }
        let hidden = isBalanceHidden()
        return IdentityBalanceCardsState(credits: Self.concealed(creditsValue(), if: hidden),
                                         shielded: Self.concealed(shielded, if: hidden))
    }

    /// Autohide Balance hides an amount; a held balance keeps its Syncing without its expected amount; a status
    /// (Syncing, Unknown) holds no amount and stays.
    private static func concealed(_ value: IdentityBalanceCardValue, if hidden: Bool) -> IdentityBalanceCardValue {
        guard hidden else { return value }
        switch value {
        case .amount:
            return .hidden
        case .syncingAmount:
            return .syncing
        case .hidden, .syncing, .unknown:
            return value
        }
    }

    /// Only the active identity's own reading counts; any other is unknown.
    private func creditsValue() -> IdentityBalanceCardValue {
        guard let reading = credits(), reading.identityId == store.scope?.identityId else { return .unknown }
        return .amount(credits: reading.credits)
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

    @ViewBuilder
    private func row(title: String, value: IdentityBalanceCardValue) -> some View {
        let item = DashUIKit.MenuItem(title: title, accessory: Self.accessory(for: value))
        if value == .hidden {
            item.accessibilityValue(Text(Self.hiddenAccessibilityValue))
        } else {
            item
        }
    }

    /// What VoiceOver reads for a concealed amount instead of its asterisks.
    static var hiddenAccessibilityValue: String {
        String(localized: "Balance hidden (More identity row)", defaultValue: "Balance hidden",
               comment: "More: VoiceOver value of an identity balance row concealed by Autohide Balance")
    }

    /// Every duff a balance holds is shown: the design system's default of 5 decimals would show a small
    /// balance as 0.
    static let dashFractionDigits = 8

    /// A whole number of duffs is drawn as a balance; a balance with a part of a duff is written out at
    /// credit precision, so a positive balance never reads as 0.
    static func accessory(for value: IdentityBalanceCardValue) -> DashUIKit.MenuItemAccessory {
        switch value {
        case .amount(let credits):
            guard credits % PlatformCreditsFormatter.creditsPerDuff == 0 else {
                return .text(PlatformCreditsFormatter.dashString(credits))
            }
            let duffs = credits / PlatformCreditsFormatter.creditsPerDuff
            return .balance(dash: Int64(clamping: duffs), maximumFractionDigits: dashFractionDigits)
        case .syncingAmount(let credits):
            guard credits % PlatformCreditsFormatter.creditsPerDuff == 0 else {
                return .text(String(
                    localized: "\(PlatformCreditsFormatter.dashString(credits)), \(value.statusText ?? "")",
                    comment: "More › identity balance row: value while a transfer holds a balance with a part of a duff (0.00000001 DASH). The first %@ = the expected balance, a Dash amount followed by DASH; the second %@ = the status «Syncing»."))
            }
            let duffs = credits / PlatformCreditsFormatter.creditsPerDuff
            return .balance(dash: Int64(clamping: duffs), fiat: value.statusText, maximumFractionDigits: dashFractionDigits)
        case .hidden, .syncing, .unknown:
            return .text(value.statusText ?? "")
        }
    }
}

#if DEBUG
#Preview("Default") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 2_934_567_000), shielded: .amount(credits: 635_860_000)))
        .padding(20)
}

#Preview("Below one duff") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 999), shielded: .amount(credits: 1_234_567)))
        .padding(20)
}

#Preview("Hidden") {
    IdentityBalanceCardsView(cards: .init(credits: .hidden, shielded: .syncing))
        .padding(20)
}

#Preview("Loading") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 2_934_567_000), shielded: .syncing))
        .padding(20)
}

#Preview("Held, expected amount") {
    // A transfer holds Identity Shielded (AC-06, AC-17): its expected balance with Syncing.
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 2_934_567_000), shielded: .syncingAmount(credits: 535_860_000)))
        .padding(20)
}

#Preview("Held, expected amount below one duff") {
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 2_934_567_000), shielded: .syncingAmount(credits: 1_234_567)))
        .padding(20)
}

#Preview("Hidden, both rows") {
    IdentityBalanceCardsView(cards: .init(credits: .hidden, shielded: .hidden))
        .padding(20)
}

#Preview("Held, expected amount not known") {
    // A transfer holds Identity Shielded and no figure is known yet: Syncing, the earlier amount is not shown.
    IdentityBalanceCardsView(cards: .init(credits: .amount(credits: 2_934_567_000), shielded: .syncing))
        .padding(20)
}

#Preview("Error") {
    IdentityBalanceCardsView(cards: .init(credits: .unknown, shielded: .unknown))
        .padding(20)
}

#Preview("Empty") {
    // A store without a scope is `unresolved`: the group draws nothing.
    IdentityBalanceCardsGroup(viewModel: IdentityBalanceCardsViewModel(
        store: IdentityShieldedAccountStore(sdk: PreviewIdentityShieldedSDK()), credits: { nil }))
        .padding(20)
}

@MainActor
private final class PreviewIdentityShieldedSDK: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}
#endif
#endif
