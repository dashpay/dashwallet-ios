//
//  SDKIdentityProfileSheet.swift
//  DashWallet
//
//  Current-user DashPay profile sheet backed by the app-owned identity
//  snapshot. It displays identity details and routes Edit to the existing
//  SDK-aware profile editor.
//

import SwiftData
import SwiftDashSDK
import SwiftUI
import DashUIKit

struct SDKIdentityProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var identityIdHex: String? = nil
    /// Owner's profile picture, read from the same identity snapshot the rest
    /// of the app renders from. nil → the deterministic initials placeholder.
    @State private var avatarURL: String?
    /// Raw identity id backing the avatar's placeholder derivation, matching
    /// what the contacts list passes for other users.
    @State private var identitySeed = Data()
    @State private var dpnsNames: [String] = []
    @State private var hasIdentity: Bool = false
    @State private var pendingContestedName: String? = nil
    /// Best-known close time of the pending contest. Starts as the
    /// submission-time estimate and is replaced by Platform's
    /// `ContestVoteState.endTime` once the contest is indexed.
    @State private var pendingVotingEndTime: Date? = nil
    @State private var copyToast: String? = nil
    /// The identity's credit balance (credits, 1000 credits = 1 duff),
    /// refreshed from Platform when the profile opens. nil until the
    /// identity row loads; read failures retain the last known balance.
    @State private var identityBalanceCredits: UInt64?
    /// 32-byte identity id the top-up transition targets.
    @State private var identityIdData: Data?
    @State private var showingBalanceInfo = false
    @State private var showingTopUp = false
    @State private var showingUsernameMarketplace = false
    @State private var showingUsernameRecovery = false
    @State private var loadedUsername: String?
    @State private var identityIsLoading = true
    @State private var balanceRefreshContext: IdentityBalanceRefresh.Context?
    @State private var balanceRefreshAttempt = 0

    private struct BalanceRefreshRequest: Hashable {
        let context: IdentityBalanceRefresh.Context?
        let attempt: Int
    }

    @State private var identityLoadTimedOut = false
    @State private var identityLoadAttempt = 0

    /// Callback invoked when the user taps Edit. Owner (HomeViewController)
    /// dismisses the sheet and pushes `RootEditProfileViewController`.
    /// Nil → no Edit button is shown (back-compat with callers that
    /// haven't wired up the edit flow yet).
    var onEditTapped: (() -> Void)?
    var identityLoadPollLimit = 20
    var snapshotProvider: () -> DWCurrentUserIdentityInfo.Snapshot = {
        DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "My Profile", comment: "SDK identity profile sheet — title"),
            showBackButton: .constant(false)
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    ProtocolCompatibilityBanner(controller: SwiftDashSDKHost.shared.protocolCompatibility)
                    Divider()
                    infoSection
                    if identityIsLoading {
                        if identityLoadTimedOut {
                            Button(String(localized: "Retry loading identity",
                                comment: "DashPay: button, a verb phrase, that tries again to load the user's Dash Platform identity after it took too long.")) {
                                DWCurrentUserIdentityInfo.shared.retryNameRefresh()
                                identityLoadTimedOut = false
                                identityLoadAttempt += 1
                            }
                        } else {
                            SwiftUI.ProgressView()
                                .accessibilityIdentifier("identityProfileLoading")
                        }
                    } else if hasIdentity {
                        if dpnsNames.isEmpty && loadedUsername == nil && pendingContestedName == nil {
                            Button(String(localized: "Finish username registration",
                                comment: "DashPay row and identity profile: title/button that resumes registering a username for an identity that has none yet.")) {
                                showingUsernameRecovery = true
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("finishUsernameRegistration")
                        }
                        namesSection
                    }
                    // Edit Profile gated on hasIdentity: the editor's
                    // Save path resolves the identity via the SDK
                    // helper, so without it the button would lead to
                    // a broken screen.
                    if onEditTapped != nil && hasIdentity && pendingContestedName == nil {
                        editButton
                    }
                    Spacer(minLength: 24)
                }
                .padding(.horizontal, 20)
                .padding(.top, 24)
            }
            .background(Color.dash.primaryBackground)
            .overlay(alignment: .bottom) {
                if let toast = copyToast {
                    Text(toast)
                        .font(.subheadline)
                        .foregroundColor(Color.dash.whiteText)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.dash.backgroundOverlay)
                        .clipShape(Capsule())
                        .padding(.bottom, 32)
                        .transition(.opacity)
                }
            }
            .onAppear(perform: reloadIdentitySnapshot)
            .task(id: "\(identityIsLoading)-\(identityLoadAttempt)") {
                // Cold launch may hydrate persistence without a registration event.
                // Only refresh reads while loading; never resume a spend here.
                for _ in 0..<identityLoadPollLimit {
                    guard identityIsLoading else { return }
                    do { try await Task.sleep(nanoseconds: 250_000_000) }
                    catch { return }
                    reloadIdentitySnapshot()
                }
                identityLoadTimedOut = identityIsLoading
            }
            .task(id: BalanceRefreshRequest(context: balanceRefreshContext, attempt: balanceRefreshAttempt)) {
                guard balanceRefreshContext != nil else { return }
                await DWCurrentUserIdentityInfo.shared.refreshCurrentBalanceFromNetwork()
                guard !Task.isCancelled else { return }
                reloadIdentitySnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated)) { _ in
                reloadIdentitySnapshot()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                refreshBalance()
            }
            .onReceive(NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)) { _ in
                restartIdentityLoading()
            }
            .onReceive(NotificationCenter.default.publisher(for: .DWCurrentNetworkDidChange)) { _ in
                restartIdentityLoading()
            }
        }
        // `onDismiss` rather than relying on the `onAppear` above: SwiftUI does
        // not re-run it for the presenting view when a `fullScreenCover` closes,
        // and a name registered or bought in the marketplace changes both
        // `dpnsNames` and `hasIdentity`.
        .fullScreenCover(isPresented: $showingUsernameRecovery, onDismiss: reloadIdentitySnapshot) {
            CreateUsernameView(
                invitationURI: nil,
                definedUsername: nil,
                // Both exits close the cover: the shielded question moved
                // to the Join DashPay sheet's privacy page, and a handoff
                // to the status row leaves this screen just the same.
                finish: { showingUsernameRecovery = false },
                handOffToStatusRow: { showingUsernameRecovery = false },
                // The form is the cover's root, so its bar shows close and
                // closing it dismisses the cover.
                onBack: { showingUsernameRecovery = false },
                leadingElement: .close)
        }
        .fullScreenCover(isPresented: $showingUsernameMarketplace,
                         onDismiss: reloadIdentitySnapshot) {
            UsernameMarketplaceScreen {
                showingUsernameMarketplace = false
            }
        }
    }

    private func restartIdentityLoading() {
        identityLoadTimedOut = false
        identityLoadAttempt += 1
        DWCurrentUserIdentityInfo.shared.retryNameRefresh()
        reloadIdentitySnapshot()
    }

    /// Shows the stored balance at once, then reads it from the network.
    private func refreshBalance() {
        reloadIdentitySnapshot()
        // Restart the view-owned task; SwiftUI cancels it on dismissal
        // and on wallet/identity changes through the request context.
        balanceRefreshAttempt += 1
    }

    private func reloadIdentitySnapshot() {
        let snapshot = snapshotProvider()
        if let identityId = snapshot.identityId,
           let wallet = SwiftDashSDKHost.shared.wallet,
           let network = SwiftDashSDKHost.shared.runningNetwork {
            balanceRefreshContext = .init(
                network: network.persistenceScope, walletId: wallet.walletId, identityId: identityId)
        } else {
            balanceRefreshContext = nil
        }
        identityIsLoading = snapshot.isLoading
        identityIdData = snapshot.identityId
        identityIdHex = snapshot.identityIdHex
        identitySeed = snapshot.identityId ?? Data()
        identityBalanceCredits = snapshot.balanceCredits
        dpnsNames = snapshot.usernames
        loadedUsername = snapshot.username
        hasIdentity = snapshot.identityId != nil
        pendingContestedName = snapshot.pendingContestedName
        pendingVotingEndTime = snapshot.pendingVotingEndTime
        avatarURL = snapshot.avatarURL
    }

    // MARK: - Edit button

    private var editButton: some View {
        Button {
            // The sheet's owner (HomeViewController) is responsible for
            // dismissing this sheet AND pushing `RootEditProfileViewController`
            // — keep the SwiftUI side free of UIKit presentation plumbing.
            dismiss()
            onEditTapped?()
        } label: {
            Text(String(localized: "Edit Profile", comment: "SDK identity profile sheet — edit button"))
                .font(.body)
                .fontWeight(.semibold)
                .foregroundColor(Color.dash.whiteText)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(Color.dash.blue)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 12) {
            // Was a hardcoded blue circle with an initial — this screen never
            // rendered the profile picture at all. `ContactAvatarView` is the
            // app's one avatar path (remote image, else the deterministic
            // placeholder that matches Android), so the owner's own profile
            // now looks the same here as it does everywhere they appear.
            ContactAvatarView(
                title: username,
                avatarURL: avatarURL,
                identitySeed: identitySeed,
                size: 96)
            Text(username)
                .font(.title2)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)
            if pendingContestedName != nil {
                VStack(spacing: 2) {
                    Label(
                        String(localized: "Voting in progress",
                            comment: "User's username request: status that masternode owners are still voting on who gets the requested username."),
                        systemImage: "clock")
                        .font(.caption)
                        .foregroundColor(.orange)
                    if let pendingVotingEndTime {
                        Text(String(localized: "Ends around \(DWDateFormatter.sharedInstance.dateAndTime(from: pendingVotingEndTime))",
                            comment: "DashPay › My profile: text under 'Voting in progress'. %@ = the date and time the vote is expected to end."))
                            .font(.caption2)
                            .foregroundColor(.dash.secondaryText)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Info rows

    private var infoSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            infoRow(
                title: String(localized: "Identity ID",
                    comment: "DashPay › Identity profile sheet: label of the row with the identity's ID, a long code. Identity = the user's account on Dash Platform."),
                value: identityIdHex ?? String(localized: "Loading…",
                    comment: "DashPay › My profile: value shown in a row (identity ID, credit balance) while it is loading."),
                monospaced: true,
                copyable: identityIdHex != nil
            )
            identityBalanceRow
        }
    }

    /// The identity's own credit balance (NOT the wallet's Platform
    /// address balance — the row this replaces read
    /// `platformPaymentCreditsAsDuffs` under a "Platform Credits" label,
    /// which showed the DIP-17 wallet balance on an identity sheet).
    /// The ⓘ explains the difference; Top Up funds it from a
    /// user-selected balance, Shielded by default.
    private var identityBalanceRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text(String(localized: "Identity Account Balance", comment: "SDK identity profile sheet — the identity's credit balance"))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                Button {
                    showingBalanceInfo = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundColor(.dash.blue)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "About the identity account balance", comment: "SDK identity profile sheet — info button"))
            }
            HStack(alignment: .center, spacing: 8) {
                Text(identityBalanceFormatted)
                    .font(.body)
                    .foregroundColor(.dash.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if identityIdData != nil {
                    Button {
                        showingTopUp = true
                    } label: {
                        Text(String(localized: "Top Up", comment: "SDK identity profile sheet — add credits to the identity"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.dash.blue)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(Color.dash.blue.opacity(0.1)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .alert(
            String(localized: "Identity Account Balance", comment: "SDK identity profile sheet — the identity's credit balance"),
            isPresented: $showingBalanceInfo
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(String(
                localized: "This balance pays Dash Platform network fees — usernames, contact requests, profile updates. It belongs to your identity, not your wallet: unlike your Core, Platform, and Shielded balances it can't be spent as regular Dash. Topping up converts Dash from a balance you choose — Shielded by default — into identity credits.",
                comment: "SDK identity profile sheet — explains the identity credit balance"))
        }
        // The sheet can change the balance without `onToppedUp`: it finishes an
        // earlier payment, and a refused top-up can still go through.
        .sheet(isPresented: $showingTopUp, onDismiss: refreshBalance) {
            if let identityIdData {
                IdentityTopUpSheet(
                    identityId: identityIdData,
                    currentBalanceCredits: identityBalanceCredits ?? 0,
                    onToppedUp: { newBalanceCredits in
                        identityBalanceCredits = newBalanceCredits
                    })
                    // Full-height: the source picker + amount chips +
                    // custom field don't fit a half sheet without
                    // clipping the confirm button.
                    .presentationDetents([.large])
            }
        }
    }

    // MARK: - DPNS names list

    /// Lists every DPNS label `getDpnsNames()` returns for the current
    /// identity (with the pending-contested label filtered out by the
    /// helper). A pending-contested name is shown separately in the header
    /// with an explicit voting status, never in this owned-names list.
    private var namesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "DPNS Names", comment: "SDK identity profile sheet — usernames list"))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(dpnsNames.enumerated()), id: \.offset) { index, name in
                    HStack {
                        Text(name)
                            .font(.body)
                            .foregroundColor(.dash.primaryText)
                        Spacer()
                        Button {
                            UIPasteboard.general.string = name
                            showCopyToast()
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .foregroundColor(.dash.secondaryText)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 12)
                    if index < dpnsNames.count - 1 {
                        Divider()
                    }
                }
                if !dpnsNames.isEmpty {
                    Divider()
                }
                Button {
                    showingUsernameMarketplace = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.dash.blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dpnsNames.isEmpty
                                ? String(localized: "Get a username", comment: "Username marketplace: profile entry point")
                                : String(localized: "Get another username", comment: "Username marketplace: profile entry point"))
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.dash.blue)
                            Text(String(
                                localized: "Buy a listed name or register an available one",
                                comment: "Username marketplace: profile entry point subtitle"))
                                .font(.caption)
                                .foregroundColor(.dash.secondaryText)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.dash.secondaryText)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    private func infoRow(title: String, value: String, monospaced: Bool, copyable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            HStack(alignment: .top, spacing: 8) {
                Text(value)
                    .font(monospaced ? .system(.body, design: .monospaced) : .body)
                    .foregroundColor(.dash.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if copyable {
                    Button {
                        UIPasteboard.general.string = value
                        showCopyToast()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .foregroundColor(.dash.secondaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Derivations

    private var username: String {
        pendingContestedName
            ?? loadedUsername
            ?? "—"
    }

    private var identityBalanceFormatted: String {
        guard let credits = identityBalanceCredits else {
            return String(localized: "Loading…", comment: "DashPay › My profile: value shown in a row (identity ID, credit balance) while it is loading.")
        }
        let duffs = credits / 1000
        if duffs == 0 {
            return String(localized: "0 DASH", comment: "SDK identity profile sheet — zero Platform credits")
        }
        return "\(duffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH"
    }

    // MARK: - Side effects

    private func showCopyToast() {
        copyToast = String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { copyToast = nil }
        }
    }


}

// MARK: - IdentityTopUpViewModel

/// Business side of the profile sheet's Top Up: one PIN/biometric gate,
/// then the funding route the user picked.
///
/// - `.shielded` (default — keeps the identity unlinked from transparent
///   coins): one `shieldedIdentityTopUpFromPool`. The identity receives the
///   whole amount; the pool pays the fee on top of it.
/// - `.platform`: one `topUpIdentityFromAccountAddresses`. The SDK selects
///   among the wallet's own Platform addresses of both types; the identity
///   receives the whole amount and the address paying first pays the fee on
///   top of it.
/// - `.transparent`: one Core asset lock + IdentityTopUp
///   (`topUpIdentityWithFunding`, account 0).
///
/// Returns the identity's post-transition credit balance.
@MainActor
final class IdentityTopUpViewModel: ObservableObject {

    enum FundingSource: CaseIterable {
        case shielded
        case platform
        case transparent

        /// The funding source that spends `network`'s balance — the internal
        /// transfer screen's bridge from its FROM side to this executor.
        init(spending network: ChainNetwork) {
            switch network {
            case .core: self = .transparent
            case .platform: self = .platform
            case .shielded: self = .shielded
            }
        }

        var title: String {
            switch self {
            case .shielded: return String(localized: "Shielded", comment: "DashPay › Identity profile › Top up: name of the private Shielded balance the top-up can be paid from. Adjective used as a name.")
            case .platform: return String(localized: "Platform", comment: "DashPay › Identity profile › Top up: name of the Platform address balance the top-up can be paid from. Platform = Dash Platform, a proper name.")
            case .transparent: return String(localized: "Core", comment: "DashPay › Identity top-up sheet: option for the source of the top-up: the wallet's balance on the main Dash chain (Dash Core). Keep it short.")
            }
        }
    }

    @Published var isProcessing = false
    @Published var errorMessage: String?
    @Published private(set) var submittedUnconfirmed = false
    /// A failure that did not prove nothing was sent: the payment may have
    /// gone out, so this screen does not offer the same top-up again.
    @Published private(set) var failedAfterPossibleSend = false
    /// The last top-up may have gone out: the screen says so and offers no
    /// other top-up.
    var mayHaveSent: Bool { submittedUnconfirmed || failedAfterPossibleSend }
    /// Why the screen offers no other top-up while `mayHaveSent`.
    @Published private(set) var possibleSendNote = PossibleSendText.message
    /// Set instead of `errorMessage` when a transparent top-up would need
    /// more inputs than one asset lock may carry: the lock to re-check once
    /// `CoreCoinConsolidationSheet` has combined the coins.
    @Published var inputLimitCheck: AssetLockInputLimit.Check?
    /// Set instead of `errorMessage` when a transparent top-up was refused
    /// beside earlier unfinished ones: `UnfinishedLocksWarningSheet` is up.
    @Published var unfinishedLocksRefusal: UnfinishedLocksRefusal?
    /// Whether the last top-up's failure proves nothing was sent
    /// (`SpendFailureProof`). False after a success or an unknown result.
    private(set) var failureSentNothing = false
    /// Set just before the top-up's SDK spend call.
    private var spendCalled = false
    private let authorizer = DWIdentityAuthorizer()

    enum TopUpError: LocalizedError {
        /// The wallet the top-up runs on is no longer the active one, or does
        /// not manage the identity. Thrown before anything is sent.
        case walletChanged

        var errorDescription: String? {
            switch self {
            case .walletChanged:
                return String(localized: "The active wallet changed. Start the top-up again.", comment: "Identity top-up refused: the identity does not belong to the active wallet")
            }
        }
    }

    /// Preset top-up amounts (duffs): 0.05 / 0.1 DASH. Small amounts are
    /// deliberately not offered — the fixed fees (especially the shielded
    /// route's) would be a large share of them. A custom
    /// amount is accepted down to `customMinimumDuffs`.
    static let presetsDuffs: [UInt64] = [5_000_000, 10_000_000]

    /// Floor for the custom amount: 0.01 DASH — well above the Rust-side
    /// minimum top-up asset lock of 50,500 duffs (mirrored from
    /// `DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs`) and large
    /// enough that the fees below can't consume it.
    static let customMinimumDuffs: UInt64 = 1_000_000

    /// Observed IdentityTopUp/from-addresses transition fee — ~0.0004 DASH
    /// ("required 41500000" credits, the measurement
    /// `PlatformPaymentIdentityFundingPolicy`'s headroom doc cites). The
    /// actual fee is metered at execution; this is the display estimate.
    static let observedTopUpTransitionFeeCredits: UInt64 = 41_500_000

    /// The Shielded top-up on screen, priced on the wallet's notes: its fee
    /// and total are exact, and the top-up runs its plan. `nil` until priced.
    @Published private(set) var shieldedQuote: ShieldedSpendQuote?
    /// Why the Shielded top-up on screen could not be priced.
    @Published private(set) var shieldedQuoteFailure: String?
    /// The latest pricing; an earlier one that ends later is dropped.
    private var pricingId = 0

    /// Prices a Shielded top-up; a test replaces it.
    var makeShieldedQuote: @MainActor (UInt64) async throws -> ShieldedSpendQuote = {
        try await ShieldedSpendQuote.current(purpose: .identityTopUp, recipientCredits: $0)
    }

    /// Prices a Shielded top-up of `amountDuffs`; `nil` clears the figures, as
    /// another source is picked or no amount is entered.
    func priceShieldedTopUp(amountDuffs: UInt64?) async {
        pricingId += 1
        let id = pricingId
        shieldedQuote = nil
        shieldedQuoteFailure = nil
        guard let amountDuffs else { return }
        do {
            let quote = try await makeShieldedQuote(amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
            guard id == pricingId else { return }
            shieldedQuote = quote
        } catch {
            guard id == pricingId, !Task.isCancelled else { return }
            shieldedQuoteFailure = ShieldedSpendQuote.pricingFailureText(error, purpose: .identityTopUp)
        }
    }

    /// Whether the Top Up button may start this top-up. One from Shielded
    /// needs the exact fee of this very amount on screen.
    func canStart(amountDuffs: UInt64?, source: FundingSource) -> Bool {
        guard canTopUp, let amountDuffs else { return false }
        guard source == .shielded else { return true }
        return shieldedQuote?.recipientCredits == amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
    }

    /// Whether a top-up may start, from any source: never after one that may
    /// have gone out.
    var canTopUp: Bool { !isProcessing && !mayHaveSent }

    /// nil = cancelled or failed (errorMessage carries the failure).
    ///
    /// A completed top-up posts `IdentityTopUpDidComplete` with the balance it
    /// returned, so Receive raises no Receipt for the wallet's own top-up; while
    /// it runs it is in `IdentityTopUpsInFlight`.
    ///
    /// `shieldedQuote`: what the confirmation of a Shielded top-up showed. It
    /// is priced again before the PIN and after it, and the top-up is refused
    /// when its total changed. `nil` fails a Shielded top-up closed.
    func topUp(
        identityId: Data, amountDuffs: UInt64, source: FundingSource, shieldedQuote: ShieldedSpendQuote?
    ) async -> UInt64? {
        let wallet = SwiftDashSDKHost.shared.wallet
        let network = SwiftDashSDKHost.shared.runningNetwork
        var key: IdentityTopUpsInFlight.Key?
        if let wallet, let network {
            key = .init(walletId: wallet.walletId, network: network, identityId: identityId)
        }
        if let key { IdentityTopUpsInFlight.shared.begin(key) }
        defer { if let key { IdentityTopUpsInFlight.shared.end(key) } }
        let balanceAfter = await executeTopUp(
            identityId: identityId, amountDuffs: amountDuffs, source: source, shieldedQuote: shieldedQuote)
        if let wallet, let network {
            IdentityTopUpDidComplete.announce(
                balanceAfter: balanceAfter,
                suppliedCredits: amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff,
                walletId: wallet.walletId,
                network: network,
                identityId: identityId)
        }
        return balanceAfter
    }

    private func executeTopUp(
        identityId: Data, amountDuffs: UInt64, source: FundingSource, shieldedQuote: ShieldedSpendQuote?
    ) async -> UInt64? {
        guard canTopUp else { return nil }
        failureSentNothing = false
        spendCalled = false
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            errorMessage = String(localized: "Wallet is not ready", comment: "DashPay › Identity profile › Top up: error when the wallet is not loaded yet and the top-up cannot start.")
            failureSentNothing = true
            return nil
        }
        isProcessing = true
        submittedUnconfirmed = false
        defer { isProcessing = false }
        // Before the prompt: a lock over the input limit is never built.
        let inputCheck = AssetLockInputLimit.Check(
            amountDuffs: amountDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
        if source == .transparent, AssetLockInputLimit.verdict(for: inputCheck) == .needsConsolidation {
            inputLimitCheck = inputCheck
            failureSentNothing = true
            return nil
        }
        // The same for a Shielded top-up whose figures are no longer true.
        if source == .shielded {
            do {
                _ = try await currentShieldedQuote(shieldedQuote, amountDuffs: amountDuffs, wallet: wallet)
            } catch {
                noteFailure(error, source: source, sentNothing: true)
                errorMessage = PossibleSendText.failure(error.localizedDescription, sentNothing: true)
                return nil
            }
        }
        // After the checks above, so a refused top-up starts no key build; before
        // the PIN prompt, so the two overlap.
        let proofTiming = source == .shielded
            ? ShieldedProverWarmup.shared.beginProofOperation(.shieldedToIdentity)
            : nil
        do {
            try await authorizer.authorize()
        } catch {
            // Backing out of the PIN prompt is not an error state.
            return nil
        }
        do {
            try IdentityCreditsTopUp.requireActiveWallet(wallet, manages: identityId)
            switch source {
            case .transparent:
                spendCalled = true
                return try await AssetLockInputLimit.mappingRefusal(inputCheck) {
                    try await wallet.topUpIdentityWithFunding(
                        identityId: identityId,
                        amountDuffs: amountDuffs,
                        accountIndex: 0)
                }

            case .platform:
                // `requireActiveWallet` above proved the wallet manages it.
                return try await IdentityCreditsTopUp(spendStarting: { [weak self] in self?.spendCalled = true })
                    .fromPlatform(
                        identityId: identityId,
                        amountDuffs: amountDuffs,
                        wallet: wallet,
                        modelContainer: modelContainer,
                        destinationOwner: .spendingWallet(wallet.walletId))

            case .shielded:
                return try await topUpFromShielded(
                    identityId: identityId,
                    amountDuffs: amountDuffs,
                    quote: shieldedQuote,
                    wallet: wallet,
                    proofTiming: proofTiming)
            }
        } catch where notedHeldRefusal(error, source: source) {
            return nil
        } catch where Self.isOutcomeUnknown(error) {
            submittedUnconfirmed = true
            errorMessage = PossibleSendText.message
            DWLogger.log("Identity top-up: result unknown, source: \(source)")
            return nil
        } catch let error as TopUpError {
            noteFailure(error, source: source)
            errorMessage = PossibleSendText.failure(error.localizedDescription, sentNothing: failureSentNothing)
            return nil
        } catch let error as ShieldedTransferCoordinator.CoordinatorError {
            // A Shielded top-up refused before the SDK reserved or sent
            // anything (`currentShieldedQuote`, `shieldedPlanChanged`).
            noteFailure(error, source: source, sentNothing: true)
            errorMessage = PossibleSendText.failure(error.localizedDescription, sentNothing: true)
            return nil
        } catch let error as PlatformPaymentIdentityFundingPolicy.PlanningError {
            // `shortfall` names one only behind a refusal the SDK classed as not sent.
            noteFailure(error, source: source, sentNothing: true)
            let text: String
            if case .insufficient(let required, let available) = error {
                text = String(localized: "Not enough funds in this balance: \((required / 1000).dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH needed, \((available / 1000).dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH available.", comment: "DashPay › My profile › Top up credits: error. First %@ = the amount needed, second %@ = the amount available, in Dash.")
            } else {
                text = error.localizedDescription
            }
            errorMessage = PossibleSendText.failure(text, sentNothing: failureSentNothing)
            return nil
        } catch {
            noteFailure(error, source: source)
            // Combining coins leads to another top-up: only after a refusal
            // that proved nothing was sent.
            if failureSentNothing, let check = AssetLockInputLimit.check(for: error) {
                inputLimitCheck = check
            } else if let refusal = UnfinishedLocksRefusal.refusal(
                in: error, payment: .topUp(identityId: identityId), walletId: wallet.walletId) {
                unfinishedLocksRefusal = refusal
            } else {
                errorMessage = PossibleSendText.failure(PlatformRefusal.text(for: error), sentNothing: failureSentNothing)
            }
            return nil
        }
    }

    /// Records a failure's proof: one that did not prove nothing was sent
    /// closes every source on this screen. `sentNothing` overrides the proof
    /// only where the failure replaced the SDK's own error, which carried it.
    private func noteFailure(_ error: Error, source: FundingSource, sentNothing: Bool? = nil) {
        failureSentNothing = sentNothing ?? SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
        failedAfterPossibleSend = !failureSentNothing
        logFailure(error, source: source)
    }

    /// Records a top-up the network refused that can still go through: one
    /// from Shielded whose notes the SDK keeps held
    /// (`PlatformRefusal.codeBehindUnconfirmedSpend`), or one from Platform the
    /// SDK keeps sending (`PlatformRefusal.codeBehindRefusedTopUp`). False for
    /// any other error. Internal so a test can hand it one.
    func notedHeldRefusal(_ error: Error, source: FundingSource) -> Bool {
        let message: String
        if let code = PlatformRefusal.codeBehindUnconfirmedSpend(error) {
            message = PlatformRefusal.heldSpendMessage(code: code)
        } else if let code = PlatformRefusal.codeBehindRefusedTopUp(error) {
            message = PlatformRefusal.refusedTopUpMessage(code: code)
        } else {
            return false
        }
        noteFailure(error, source: source, sentNothing: false)
        possibleSendNote = message
        errorMessage = message
        return true
    }

    private func logFailure(_ error: Error, source: FundingSource) {
        DWLogger.log("Identity top-up: failed (\(type(of: AssetLockInputLimit.innermost(error)))), source: \(source), "
            + "spend called: \(spendCalled), sent nothing: \(failureSentNothing), "
            + "may have sent: \(failedAfterPossibleSend)")
    }

    /// Whether the top-up that failed with `error` may have been submitted, so
    /// that another one could pay twice. Of the wallet's own errors only one
    /// the SDK classed as not sent rules that out; one it gave no class does
    /// not. A top-up refused beside an earlier unfinished one sent nothing
    /// whatever its class, which is the earlier lock's (`UnfinishedLocksRefusal`).
    nonisolated static func isOutcomeUnknown(_ error: Error) -> Bool {
        if UnfinishedLocksRefusal.isRefusal(error) { return false }
        switch error {
        case SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
             PlatformWalletError.shieldedSpendUnconfirmed, is CancellationError:
            return true
        default:
            guard let error = error as? PlatformWalletError else { return false }
            return error.payment?.delivery != .notSent
        }
    }

    /// The privacy default: private pool → identity, in one transition.
    private func topUpFromShielded(
        identityId: Data,
        amountDuffs: UInt64,
        quote: ShieldedSpendQuote?,
        wallet: ManagedPlatformWallet,
        proofTiming: ShieldedProofTiming?
    ) async throws -> UInt64 {
        guard let manager = SwiftDashSDKHost.shared.manager else {
            throw SwiftDashSDKContactsService.ServiceError.noWallet
        }
        guard let balanceBefore = try? wallet.managedIdentity(identityId: identityId).getBalance() else {
            throw TopUpError.walletChanged
        }
        let current = try await currentShieldedQuote(quote, amountDuffs: amountDuffs, wallet: wallet)
        spendCalled = true
        let spend = {
            try await ShieldedPoolSpend.topUpIdentity(
                identityId, on: manager, quote: current, wallet: wallet, balanceBefore: balanceBefore)
        }
        guard let proofTiming else { return try await spend() }
        return try await proofTiming.measure(spend)
    }

    /// The confirmed quote priced again now; throws when it is not for this
    /// top-up or its total changed. Sends nothing.
    private func currentShieldedQuote(
        _ quote: ShieldedSpendQuote?, amountDuffs: UInt64, wallet: ManagedPlatformWallet
    ) async throws -> ShieldedSpendQuote {
        guard let manager = SwiftDashSDKHost.shared.manager else {
            throw ShieldedTransferCoordinator.CoordinatorError.noManager
        }
        if let refusal = ShieldedTransferCoordinator.poolSizeRefusal(
            poolNoteCount: ShieldedIdentityFundingReadiness.shared.latchedPoolNoteCount) {
            throw refusal
        }
        let confirmed = try ShieldedPoolSpend.confirmed(
            quote, walletId: wallet.walletId,
            recipientCredits: amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        ) { $0 == .identityTopUp }
        return try await ShieldedPoolSpend.renewed(confirmed, on: manager)
    }
}

// MARK: - IdentityCreditsTopUp

/// The identity top-up from Platform credits, throwing. `IdentityTopUpViewModel` and the external send call it after
/// they have authenticated; it never prompts.
@MainActor
struct IdentityCreditsTopUp {
    /// Called right before the SDK spend call: from then on a failure proves nothing sent only by Rust's class
    /// (`SpendFailureProof`).
    var spendStarting: () -> Void = {}

    /// Own Platform addresses, classical and post-quantum → identity. The SDK
    /// selects the inputs on the balances it reads from Platform; the cached
    /// ones only word a refusal it made before sending.
    ///
    /// `destinationOwner` is the caller's reading of whose `identityId` is: the Top Up sheet proved it the wallet's,
    /// the new Send passes what its Confirm showed.
    func fromPlatform(
        identityId: Data,
        amountDuffs: UInt64,
        wallet: ManagedPlatformWallet,
        modelContainer: ModelContainer,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> UInt64 {
        // Signs on the running wallet's network (#1679).
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw IdentityTopUpViewModel.TopUpError.walletChanged
        }
        let coordinator = PlatformAddressSyncCoordinator.shared
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        do {
            spendStarting()
            let newBalance = try await IdentityTopUpFromAddresses.recordedTopUp(
                spendingWalletId: wallet.walletId, identityId: identityId, amountCredits: credits,
                destinationOwner: destinationOwner, ledger: .live
            ) {
                try await wallet.topUpIdentityFromAccountAddresses(
                    identityId: identityId,
                    accountIndex: coordinator.fundingAccountIndex ?? 0,
                    amountCredits: credits,
                    feeReserveCredits: PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits,
                    signer: signer)
            }
            coordinator.syncAfterIdentityFunding()
            return newBalance
        } catch {
            throw PlatformPaymentIdentityFundingPolicy.shortfall(
                behind: error,
                candidates: (try? PlatformPaymentIdentityFundingPolicy.candidates(
                    walletId: wallet.walletId, modelContainer: modelContainer)) ?? [],
                targetCredits: credits)
        }
    }

    /// Refuses a top-up whose wallet is no longer the active one or does not
    /// manage the identity. The Platform and Shielded calls top up any identity,
    /// so without this a wallet switch after the identity was read would pay
    /// another wallet's identity.
    static func requireActiveWallet(_ wallet: ManagedPlatformWallet, manages identityId: Data) throws {
        guard SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId,
              (try? wallet.managedIdentity(identityId: identityId)) != nil else {
            throw IdentityTopUpViewModel.TopUpError.walletChanged
        }
    }
}

// MARK: - IdentityTopUpFromAddresses

/// The identity top-up from the wallet's Platform addresses that History shows: it runs the SDK call and records the
/// send (`CreditSendLedger`) for the spending wallet, with the credits the identity is given. Used by
/// `IdentityCreditsTopUp.fromPlatform`. The registration's top-ups from Platform addresses
/// (`DWIdentityRegistrationCoordinator`) call the SDK directly and are not recorded.
@MainActor
enum IdentityTopUpFromAddresses {
    /// The recording of the top-up around its SDK call (`spend`): an identity destination, so always a row
    /// (`CreditSendLedger.recordingExternal`), settled by `outcome(of:)`.
    static func recordedTopUp(
        spendingWalletId: Data, identityId: Data, amountCredits: UInt64,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> UInt64
    ) async throws -> UInt64 {
        let send = CreditSend(
            source: .platform, destinationKind: .identity, destination: identityId.toBase58String(),
            amountCredits: amountCredits)
        return try await CreditSendLedger.recordingExternal(
            send, spendingWalletId: spendingWalletId, destinationOwner: destinationOwner, context: ledger,
            classify: outcome(of:), spend)
    }

    /// What a failed top-up from Platform addresses did: the one reading the ledger and the new Send's executor
    /// (`LiveIdentityTopUpFromCredits`) share. A wallet removed or re-created before the broadcast
    /// (`isRemovedBeforeSend`) sent nothing; every other error is read by `SendOutcome(error:)`.
    static func outcome(of error: Error) -> SendOutcome {
        if let error = error as? PlatformWalletError, isRemovedBeforeSend(error) { return .notSent(.failed) }
        return SendOutcome(error: error)
    }

    /// FFI 98 on this path is `WalletRemovedBeforeSend`: the wallet was removed or re-created before the top-up was
    /// broadcast (signing may already have run), so nothing was sent and the send starts over from preparation. Only
    /// when the wallet classes it not sent: a 98 it classes maybe sent or lock held, or does not class, proves nothing
    /// (`SpendFailureProof`).
    nonisolated static func isRemovedBeforeSend(_ error: PlatformWalletError) -> Bool {
        guard case .notFound = error else { return false }
        switch error.delivery {
        case .notSent?: return true
        case .maybeSent?, .lockHeld?, nil: return false
        }
    }
}

// MARK: - IdentityTopUpSheet

/// Amount + funding-source picker and confirm for topping up the
/// identity's credit balance (Shielded by default). Nothing is signed or
/// broadcast until Confirm passes the PIN gate.
struct IdentityTopUpSheet: View {
    let identityId: Data
    let currentBalanceCredits: UInt64
    let onToppedUp: (UInt64) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel = IdentityTopUpViewModel()
    /// A Shielded top-up is priced again when this balance changes.
    @ObservedObject private var balances = PlatformAddressSyncCoordinator.shared
    /// nil = the Custom chip is selected and `customText` carries the amount.
    @State private var selectedPresetDuffs: UInt64? = IdentityTopUpViewModel.presetsDuffs[0]
    @State private var customText = ""
    @FocusState private var customFieldFocused: Bool
    /// Shielded is the privacy default; the transparent-side sources are
    /// an explicit opt-in behind the linkability warning.
    @State private var source: IdentityTopUpViewModel.FundingSource = .shielded

    var body: some View {
        // Scrollable so every action stays reachable at large Dynamic
        // Type sizes.
        ScrollView {
            VStack(spacing: 0) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 34))
                    .foregroundColor(.dash.blue)
                    .frame(width: 72, height: 72)
                    .background(Circle().fill(Color.dash.blue.opacity(0.08)))
                    .padding(.top, 28)

                Text(String(localized: "Top Up Identity Balance", comment: "Identity top-up sheet — title"))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(.dash.primaryText)
                    .padding(.top, 16)

                Text(String(
                    localized: "Convert Dash into identity credits to pay for Platform actions like contact requests and profile updates.",
                    comment: "Identity top-up sheet — body"))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
                    .padding(.top, 8)

                VStack(alignment: .leading, spacing: 8) {
                    Text(String(localized: "Pay from", comment: "Identity top-up sheet — funding source picker label"))
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                    Picker(String(localized: "Pay from", comment: "Identity top-up sheet — funding source picker label"), selection: $source) {
                        ForEach(IdentityTopUpViewModel.FundingSource.allCases, id: \.self) { candidate in
                            Text(candidate.title).tag(candidate)
                        }
                    }
                    .pickerStyle(.segmented)
                    if source == .shielded {
                        Text(String(
                            localized: "Recommended: paying from your Shielded balance keeps your identity unlinked from your transparent coins.",
                            comment: "Identity top-up sheet — shielded source note"))
                            .font(.system(size: 12))
                            .foregroundColor(.dash.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label {
                            Text(String(
                                localized: "Funding from a transparent balance publicly links those coins to your identity on the Dash chain. For privacy, pay from your Shielded balance.",
                                comment: "Identity top-up sheet — linkability warning for transparent-side sources"))
                                .font(.system(size: 12))
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 12))
                        }
                        .foregroundColor(.orange)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)

                HStack(spacing: 10) {
                    ForEach(IdentityTopUpViewModel.presetsDuffs, id: \.self) { duffs in
                        amountChip(isSelected: selectedPresetDuffs == duffs) {
                            selectedPresetDuffs = duffs
                            customFieldFocused = false
                        } content: {
                            VStack(spacing: 2) {
                                Text(verbatim: "\(duffs.dashAmount.formattedDashAmountWithoutCurrencySymbol)")
                                    .font(.system(size: 15, weight: .semibold))
                                Text(CurrencyExchanger.shared.fiatAmountString(for: duffs.dashAmount))
                                    .font(.system(size: 11))
                                    .opacity(0.75)
                            }
                        }
                    }
                    amountChip(isSelected: selectedPresetDuffs == nil) {
                        selectedPresetDuffs = nil
                        customFieldFocused = true
                    } content: {
                        VStack(spacing: 2) {
                            Text(String(localized: "Custom", comment: "Identity top-up sheet — free amount chip"))
                                .font(.system(size: 15, weight: .semibold))
                            Text(verbatim: "···")
                                .font(.system(size: 11))
                                .opacity(0.75)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)

                if selectedPresetDuffs == nil {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(
                            String(localized: "Amount in DASH", comment: "Identity top-up sheet — custom amount placeholder"),
                            text: $customText)
                            .keyboardType(.decimalPad)
                            .focused($customFieldFocused)
                            .font(.system(size: 16, weight: .semibold))
                            .padding(12)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.dash.secondaryBackground))
                        if let duffs = customDuffs {
                            Text(CurrencyExchanger.shared.fiatAmountString(for: duffs.dashAmount))
                                .font(.system(size: 12))
                                .foregroundColor(.dash.secondaryText)
                        } else if !customText.isEmpty {
                            Text(String(localized: "Enter at least \(IdentityTopUpViewModel.customMinimumDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH",
                                comment: "DashPay › Identity profile › Top up: error, custom amount below the minimum. %@ = the minimum Dash amount, no sign (e.g. 0.001)."))
                                .font(.system(size: 12))
                                .foregroundColor(.orange)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 10)
                }

                VStack(spacing: 6) {
                    if source == .shielded {
                        // Exact: the top-up runs the plan these come from.
                        let cost = TransferCost.shieldedPool(viewModel.shieldedQuote)
                        costRow(
                            String(localized: "Network fee", comment: "DashPay › Identity profile › Top up: label of the row with the fee paid to the network for the top-up."),
                            cost.feeText ?? TransferConfirmSummary.unavailable)
                        costRow(
                            String(localized: "Total", comment: "DashPay › Identity profile › Top up: label of the row with the amount plus the network fee. Noun."),
                            cost.totalText ?? TransferConfirmSummary.unavailable)
                    } else {
                        costRow(
                            String(localized: "Estimated fees", comment: "Identity top-up sheet — fee estimate line"),
                            estimatedFeeText)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 14)

                if source == .shielded, let failure = viewModel.shieldedQuoteFailure {
                    Text(failure)
                        .scaledSystemFont(size: 12, relativeTo: .caption)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                }

                Text(String(localized: "From Core, fees are taken from the amount. From Shielded and Platform, they are added on top.", comment: "Identity top-up sheet — fee note"))
                    .font(.system(size: 12))
                    .foregroundColor(.dash.tertiaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
                    .padding(.top, 8)

                Button {
                    confirm()
                } label: {
                    if viewModel.isProcessing {
                        SwiftUI.ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    } else {
                        Text(String(localized: "Top Up", comment: "SDK identity profile sheet — add credits to the identity"))
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color.dash.whiteText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.dash.blue)
                            .cornerRadius(12)
                    }
                }
                .disabled(!viewModel.canStart(amountDuffs: effectiveDuffs, source: source))
                .opacity(viewModel.canStart(amountDuffs: effectiveDuffs, source: source) ? 1 : 0.55)
                .padding(.horizontal, 20)
                .padding(.top, 20)

                // Why Top Up stays off after a top-up that may have gone out.
                if viewModel.mayHaveSent, !viewModel.isProcessing {
                    Text(viewModel.possibleSendNote)
                        .scaledSystemFont(size: 13, relativeTo: .footnote)
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                }

                Button {
                    dismiss()
                } label: {
                    Text(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.dash.blue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .disabled(viewModel.isProcessing)
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }
        }
        .background(Color.dash.primaryBackground)
        .interactiveDismissDisabled(viewModel.isProcessing)
        .alert(
            viewModel.mayHaveSent
                ? String(localized: "Confirmation pending",
                    comment: "Title of the warning when a payment, purchase or registration was sent but its result is not confirmed yet.")
                : String(localized: "Error", comment: "Title of an error alert. Noun."),
            isPresented: Binding(
                get: { viewModel.errorMessage != nil },
                set: { if !$0 { viewModel.errorMessage = nil } })
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
        .coreCoinConsolidationSheet(check: $viewModel.inputLimitCheck)
        .unfinishedLocksWarningSheet(refusal: $viewModel.unfinishedLocksRefusal, payAgain: confirm)
        .task(id: ShieldedPricing(amountDuffs: shieldedDuffs, balance: balances.shieldedBalanceState)) {
            // The running top-up keeps the figures it was confirmed with.
            guard !viewModel.isProcessing else { return }
            await viewModel.priceShieldedTopUp(amountDuffs: shieldedDuffs)
        }
    }

    /// What the figures of a Shielded top-up depend on.
    private struct ShieldedPricing: Equatable {
        let amountDuffs: UInt64?
        let balance: ShieldedBalanceState
    }

    /// The amount to price from the shielded pool; `nil` for another source.
    private var shieldedDuffs: UInt64? {
        source == .shielded ? effectiveDuffs : nil
    }

    private func costRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(.dash.secondaryText)
            Spacer()
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.dash.primaryText)
        }
    }

    /// Shared chip chrome for the preset and Custom amount buttons.
    private func amountChip<Content: View>(
        isSelected: Bool,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Button(action: action) {
            content()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isSelected ? Color.dash.blue.opacity(0.12) : Color.dash.secondaryBackground))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isSelected ? Color.dash.blue : .clear, lineWidth: 1.5))
                .foregroundColor(isSelected ? .dash.blue : .dash.primaryText)
        }
        .buttonStyle(.plain)
    }

    /// Parsed custom amount in duffs; nil when absent or below the floor.
    private var customDuffs: UInt64? {
        let normalized = customText
            .trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        guard let dash = Decimal(string: normalized), dash > 0, dash <= 1000 else { return nil }
        let duffsDecimal = dash * Decimal(kOneDash)
        guard let duffs = UInt64(exactly: NSDecimalNumber(decimal: duffsDecimal).int64Value),
              duffs >= IdentityTopUpViewModel.customMinimumDuffs else { return nil }
        return duffs
    }

    /// The amount the Top Up button will submit — preset or valid custom.
    private var effectiveDuffs: UInt64? {
        selectedPresetDuffs ?? customDuffs
    }

    private var estimatedFeeText: String {
        let duffs = IdentityTopUpViewModel.observedTopUpTransitionFeeCredits / 1000
        return String(localized: "~\(duffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH (≈ \(CurrencyExchanger.shared.fiatAmountString(for: duffs.dashAmount)))", comment: "DashPay: estimated network fee. First %@ = amount in Dash (e.g. 0.0001), second %@ = the same in local currency. ~ = about.")
    }

    private func confirm() {
        guard let amountDuffs = effectiveDuffs else { return }
        let source = source
        let quote = source == .shielded ? viewModel.shieldedQuote : nil
        Task {
            if let newBalance = await viewModel.topUp(
                identityId: identityId,
                amountDuffs: amountDuffs,
                source: source,
                shieldedQuote: quote) {
                onToppedUp(newBalance)
                dismiss()
            } else if !viewModel.mayHaveSent {
                // The figures may be the reason: show the current ones.
                await viewModel.priceShieldedTopUp(amountDuffs: shieldedDuffs)
            }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Isolated UI-test launch surface. Does not initialize or modify a real wallet.
@objc(DWUsernameRecoveryUITestFixture)
final class DWUsernameRecoveryUITestFixture: NSObject {
    @objc static func makeViewControllerIfRequested() -> UIViewController? {
        guard ProcessInfo.processInfo.environment["DPNS_RECOVERY_UI_TEST"] == "1" else { return nil }
        return UIHostingController(rootView: Fixture())
    }

    private struct Fixture: View {
        @State private var loading = true

        var body: some View {
            SDKIdentityProfileSheet(
                identityLoadPollLimit: ProcessInfo.processInfo.environment["DPNS_RECOVERY_UI_HYDRATION"] == "1" ? 240 : 20,
                snapshotProvider: {
                .init(isLoading: loading, namesAreLoaded: !loading, balanceCredits: 9_639_634_780,
                      identityId: Data(repeating: 1, count: 32), identityIdHex: String(repeating: "01", count: 32),
                      username: nil, usernames: [], displayName: nil, avatarURL: nil, publicMessage: nil)
            })
            .overlay(alignment: .bottom) {
                HStack {
                    Button("Load identity fixture" as String) { loading = false }
                        .accessibilityIdentifier("loadIdentityFixture")
                    Button("Switch identity fixture" as String) {
                        loading = true
                        NotificationCenter.default.post(name: .DWCurrentNetworkDidChange, object: nil)
                    }
                    .accessibilityIdentifier("switchIdentityFixture")
                }
            }
        }
    }
}
#endif
