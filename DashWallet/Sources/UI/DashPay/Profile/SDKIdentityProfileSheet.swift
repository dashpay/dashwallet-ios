//
//  SDKIdentityProfileSheet.swift
//  DashWallet
//
//  Current-user DashPay profile sheet backed by the app-owned identity
//  snapshot. It displays identity details and routes Edit to the existing
//  SDK-aware profile editor.
//

import Combine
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
    /// Whether the wallet has an active identity — registered and main — so the shielded-address section
    /// is shown (AC-10).
    @State private var showsShieldedAddress = false
    /// Whether the scope owner has decided the wallet's active identity yet, and what it decided.
    @State private var identityShieldedState: IdentityShieldedState = .unresolved
    /// This opening's shielded-address section; a new opening starts from «Checking» (AC-06).
    @StateObject private var shieldedAddress = ProfileShieldedAddressSectionViewModel.live()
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
    /// Asks for Top Up: Home's credits banner routes its Top Up here, sent once My Profile is on screen.
    var topUpRequests: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    /// A Top Up asked for while the identity was loading, opened once it is loaded. It lives only while that load
    /// runs: a load that ends with no identity or times out, or a wallet or network switch, drops it.
    @State private var topUpRequested = false

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "My Profile", comment: "SDK identity profile sheet — title"),
            showBackButton: .constant(false)
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    ProtocolCompatibilityBanner(controller: SwiftDashSDKHost.shared.protocolCompatibility)
                    #if DASHPAY
                    ProfileShieldedAddressCreditsBanner(model: .live(), onTopUp: openTopUp)
                    #endif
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
                    // Shown for a known identity whether or not its names have loaded: the section reads and shows
                    // its own state, «not ready» and «checking» included.
                    if hasIdentity && showsShieldedAddress {
                        Divider()
                        ProfileShieldedAddressSection(state: shieldedAddress.display,
                                                      onCheckAgain: shieldedAddress.checkAgain)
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
            // One opening of My Profile is one opening of the shielded-address section, whether or not the
            // section is shown at the moment: hiding and showing it again restarts nothing.
            .onAppear { shieldedAddress.onAppear() }
            .onDisappear {
                // A cover or a sheet shown over My Profile hides this view without closing My Profile, and SwiftUI
                // does not run `onAppear` again when a full-screen cover closes: only closing My Profile ends it.
                guard !Self.coversMyProfile(recovery: showingUsernameRecovery,
                                            marketplace: showingUsernameMarketplace,
                                            topUp: showingTopUp) else { return }
                shieldedAddress.onDisappear()
            }
            .onReceive(topUpRequests) { openTopUp() }
            .onReceive(PlatformAddressSyncCoordinator.shared.identityShielded.$state) { state in
                identityShieldedState = state
                updateShieldedAddressVisibility()
            }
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
                if identityLoadTimedOut, topUpRequested {
                    // A Top Up request waits only while this load runs: it does not open later unasked.
                    DWLogger.log("PROFILE-SHIELDED topUp dropped reason=identityLoadTimedOut")
                    topUpRequested = false
                }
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
            .onReceive(shieldedAddress.$confirmedChanges.dropFirst()) { _ in
                // A confirmed profile change was paid from the credits: read them again (AC-02).
                balanceRefreshAttempt += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                reloadIdentitySnapshot()
                // Restart the view-owned task; SwiftUI cancels it on dismissal
                // and on wallet/identity changes through the request context.
                balanceRefreshAttempt += 1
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
        // A Top Up asked for the identity before the switch is not opened for the one after it.
        topUpRequested = false
        identityLoadTimedOut = false
        identityLoadAttempt += 1
        DWCurrentUserIdentityInfo.shared.retryNameRefresh()
        reloadIdentitySnapshot()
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
        updateShieldedAddressVisibility()
        pendingContestedName = snapshot.pendingContestedName
        pendingVotingEndTime = snapshot.pendingVotingEndTime
        avatarURL = snapshot.avatarURL
        // Top Up needs the identity's id: a request waits until it is loaded.
        if topUpRequested, identityIdData != nil {
            topUpRequested = false
            openTopUp()
        } else if topUpRequested, !identityIsLoading {
            // Loading ended with no identity: the request ends with it, so no Top Up opens later unasked.
            DWLogger.log("PROFILE-SHIELDED topUp dropped reason=noIdentity")
            topUpRequested = false
        }
    }

    /// The existing Top Up of the identity's credits, also from the credits banner. While the identity loads the
    /// request waits and Top Up opens once it is loaded.
    private func openTopUp() {
        guard identityIdData != nil else {
            // Top Up needs the identity's id: while it loads the request waits; with none loaded there is nothing to top up.
            let waits = identityIsLoading && !identityLoadTimedOut
            DWLogger.log("PROFILE-SHIELDED topUp \(waits ? "waits reason=identityLoading" : "skipped reason=noIdentity")")
            topUpRequested = waits
            return
        }
        DWLogger.log("PROFILE-SHIELDED topUp opened")
        showingTopUp = true
    }

    /// Whether one of My Profile's own covers or sheets is shown over it (My Profile stays open beneath).
    static func coversMyProfile(recovery: Bool, marketplace: Bool, topUp: Bool) -> Bool {
        recovery || marketplace || topUp
    }

    private func updateShieldedAddressVisibility() {
        showsShieldedAddress = Self.showsShieldedAddressSection(
            hasIdentity: hasIdentity,
            candidates: DWCurrentUserIdentityInfo.shared.hostWalletIdentityShieldedCandidates(),
            state: identityShieldedState)
    }

    /// The shielded-address section is shown while the wallet has an active identity — a registered, main one,
    /// the identity the Identity Shielded scope is resolved from — or may have one that is not known yet (AC-10,
    /// AC-13): hidden without any identity, when the stored identities have no active one, or once the scope
    /// owner decided there is none. While the stored identities cannot be read yet (the host is starting) and
    /// the wallet has an identity, the section is shown and says Identity Shielded is not ready yet.
    static func showsShieldedAddressSection(hasIdentity: Bool, candidates: [IdentityShieldedIdentityCandidate]?,
                                            state: IdentityShieldedState) -> Bool {
        guard hasIdentity else { return false }
        if let candidates, IdentityShieldedIdentityCandidate.active(in: candidates) == nil { return false }
        switch state {
        case .noIdentity:
            return false
        case .unresolved, .syncing, .unknown, .available, .held:
            return true
        }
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
        .sheet(isPresented: $showingTopUp) {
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
///   coins): two steps. Step 1 unshields the amount from the Orchard pool
///   to the wallet's own next Platform receive address
///   (`shieldedUnshield`, proven execution). Step 2 claims the landed
///   credits minus the policy fee headroom from that address into an
///   IdentityTopUp (`topUpIdentityFromAddresses` — its fee comes out of the
///   supplied credits, so the identity receives "most" of the amount and
///   the unclaimed headroom stays in the Platform balance).
/// - `.platform`: one `topUpIdentityFromAddresses` over inputs selected by
///   `PlatformPaymentIdentityFundingPolicy` (same policy the registration
///   coordinator uses).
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
            case .shielded: return String(localized: "Shielded",
                comment: "DashPay › Identity profile › Top up: name of the private Shielded balance the top-up can be paid from. Adjective used as a name.")
            case .platform: return String(localized: "Platform",
                comment: "DashPay › Identity profile › Top up: name of the Platform address balance the top-up can be paid from. Platform = Dash Platform, a proper name.")
            case .transparent: return String(localized: "Core",
                comment: "DashPay › Identity top-up sheet: option for the source of the top-up: the wallet's balance on the main Dash chain (Dash Core). Keep it short.")
            }
        }
    }

    @Published var isProcessing = false
    @Published var errorMessage: String?
    @Published private(set) var submittedUnconfirmed = false
    @Published private(set) var movedToPlatform = false
    /// A failure that did not prove nothing was sent: the payment may have
    /// gone out, so this screen does not offer the same top-up again.
    @Published private(set) var failedAfterPossibleSend = false
    /// The last top-up may have gone out: the screen says so and offers no
    /// other top-up.
    var mayHaveSent: Bool { submittedUnconfirmed || failedAfterPossibleSend }
    /// Set instead of `errorMessage` when a transparent top-up would need
    /// more inputs than one asset lock may carry: the lock to re-check once
    /// `CoreCoinConsolidationSheet` has combined the coins.
    @Published var inputLimitCheck: AssetLockInputLimit.Check?
    /// User-visible progress for the shielded route's two steps.
    @Published var stepLabel: String?
    /// Whether the last top-up's failure proves nothing was sent
    /// (`SpendFailureProof`). False after a success or an unknown result.
    private(set) var failureSentNothing = false
    /// Set just before the top-up's first SDK spend call.
    private var spendCalled = false
    /// Set just before the shielded route's second leg, Platform → identity.
    private var secondLegCalled = false
    private let authorizer = DWIdentityAuthorizer()

    enum TopUpError: LocalizedError {
        case noPlatformReceiveAddress
        case movedToPlatform(Error)
        case secondLegCancelled
        /// The wallet the top-up runs on is no longer the active one, or does
        /// not manage the identity. Thrown before anything is sent.
        case walletChanged

        var errorDescription: String? {
            switch self {
            case .walletChanged:
                return String(localized: "The active wallet changed. Start the top-up again.", comment: "Identity top-up refused: the identity does not belong to the active wallet")
            case .noPlatformReceiveAddress:
                return String(localized: "No Platform receive address is available yet — wait for the Platform sync to finish and try again.", comment: "Identity top-up sheet — missing unshield destination")
            case .secondLegCancelled:
                return String(localized: "The identity top-up result could not be confirmed. Check your balances before continuing.", comment: "Identity top-up second leg cancelled")
            case .movedToPlatform(let error):
                return String(
                    localized: "Dash was moved to your Platform balance. Finish the top-up from Platform after reviewing the amount again.",
                    comment: "Identity top-up stopped after successful unshield") + " " + error.localizedDescription
            }
        }
    }

    /// Preset top-up amounts (duffs): 0.05 / 0.1 DASH. Small amounts are
    /// deliberately not offered — the fixed fees (especially the shielded
    /// route's unshield step) would be a large share of them. A custom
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

    /// Display fee estimate (credits) for a route: the consensus-pinned
    /// unshield minimum (shielded route only, via the pure
    /// `estimateShieldedFee` FFI) plus the observed top-up transition fee.
    /// The transparent route also pays a small Core miner fee on top.
    /// `nil` when the shielded route's unshield estimate is unavailable —
    /// callers show "no number" rather than only the transition fee.
    static func estimatedFeeCredits(source: FundingSource) -> UInt64? {
        let unshieldFee: UInt64
        if source == .shielded {
            // `nil`, not `0`, when there is no estimate — see the doc above.
            // Reporting a zero fee for an unknown one is a number the user
            // would act on.
            guard let estimate = try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .unshield, numActions: 2) else {
                return nil
            }
            unshieldFee = estimate
        } else {
            unshieldFee = 0
        }
        return unshieldFee + observedTopUpTransitionFeeCredits
    }

    /// Why a transfer holds the Shielded balance (the sync owner's published hold), `nil` when it does not; tests
    /// bring their own.
    var shieldedHoldReason: @MainActor () -> ShieldedHoldReason? = {
        PlatformAddressSyncCoordinator.shared.shieldedHolds.reason(of: 0)
    }

    /// The reason a held Shielded balance cannot fund the top-up (the SCR-04 text); `nil` when it can.
    var shieldedHeldNote: String? { shieldedHoldReason()?.heldBannerText }
    private var holdObserver: AnyCancellable?

    init() {
        // A hold of Shielded starting or ending changes whether Shielded can fund the top-up.
        holdObserver = PlatformAddressSyncCoordinator.shared.$shieldedHolds
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// A settled first leg must not unshield again on this screen, nor a held Shielded balance fund a top-up.
    func canTopUp(from source: FundingSource) -> Bool {
        !isProcessing && !mayHaveSent
            && !(source == .shielded && (movedToPlatform || shieldedHoldReason() != nil))
    }

    /// nil = cancelled or failed (errorMessage carries the failure).
    ///
    /// A completed top-up posts `IdentityTopUpDidComplete` with the balance it
    /// returned, so Receive raises no Receipt for the wallet's own top-up; while
    /// it runs it is in `IdentityTopUpsInFlight`.
    func topUp(identityId: Data, amountDuffs: UInt64, source: FundingSource) async -> UInt64? {
        let wallet = SwiftDashSDKHost.shared.wallet
        let network = SwiftDashSDKHost.shared.runningNetwork
        var key: IdentityTopUpsInFlight.Key?
        if let wallet, let network {
            key = .init(walletId: wallet.walletId, network: network, identityId: identityId)
        }
        if let key { IdentityTopUpsInFlight.shared.begin(key) }
        defer { if let key { IdentityTopUpsInFlight.shared.end(key) } }
        let balanceAfter = await executeTopUp(identityId: identityId, amountDuffs: amountDuffs, source: source)
        if let wallet, let network {
            IdentityTopUpDidComplete.announce(
                balanceAfter: balanceAfter,
                suppliedCredits: Self.suppliedCredits(amountDuffs: amountDuffs, source: source),
                walletId: wallet.walletId,
                network: network,
                identityId: identityId,
                origin: .holderTopUp)
        }
        return balanceAfter
    }

    /// Records a failure's proof: one that did not prove nothing was sent
    /// closes every source on this screen.
    private func noteFailure(_ error: Error, source: FundingSource) {
        failureSentNothing = SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
        failedAfterPossibleSend = !failureSentNothing
        logFailure(error, source: source)
    }

    private func logFailure(_ error: Error, source: FundingSource) {
        DWLogger.log("Identity top-up: failed (\(type(of: AssetLockInputLimit.innermost(error)))), source: \(source), "
            + "spend called: \(spendCalled), sent nothing: \(failureSentNothing), "
            + "may have sent: \(failedAfterPossibleSend), moved to Platform: \(movedToPlatform), "
            + "second leg called: \(secondLegCalled)")
    }

    /// The credits `source` hands to the identity for `amountDuffs`, before
    /// the transition's fee: the whole amount, except on the Shielded route,
    /// which claims it less the policy's fee headroom (the headroom stays at
    /// the wallet's own Platform address).
    static func suppliedCredits(amountDuffs: UInt64, source: FundingSource) -> UInt64 {
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        guard source == .shielded, credits > PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits else {
            return credits
        }
        return credits - PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits
    }

    private func executeTopUp(identityId: Data, amountDuffs: UInt64, source: FundingSource) async -> UInt64? {
        guard canTopUp(from: source) else {
            // Held after the screen checked it: refused before any spend, and said so.
            if source == .shielded, let reason = shieldedHoldReason() {
                errorMessage = ShieldedSpendRefusal.held(reason).localizedDescription
                failureSentNothing = true
            }
            return nil
        }
        failureSentNothing = false
        spendCalled = false
        secondLegCalled = false
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            errorMessage = String(localized: "Wallet is not ready",
                comment: "DashPay › Identity profile › Top up: error when the wallet is not loaded yet and the top-up cannot start.")
            failureSentNothing = true
            return nil
        }
        isProcessing = true
        submittedUnconfirmed = false
        defer {
            isProcessing = false
            stepLabel = nil
        }
        // Before the prompt: a lock over the input limit is never built.
        let inputCheck = AssetLockInputLimit.Check(
            amountDuffs: amountDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
        if source == .transparent, AssetLockInputLimit.verdict(for: inputCheck) == .needsConsolidation {
            inputLimitCheck = inputCheck
            failureSentNothing = true
            return nil
        }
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
                return try await IdentityCreditsTopUp(
                    stepChanged: { [weak self] in self?.stepLabel = $0 },
                    spendStarting: { [weak self] in self?.spendCalled = true },
                    secondLegStarting: { [weak self] in self?.secondLegCalled = true })
                    .fromShielded(
                        identityId: identityId,
                        amountDuffs: amountDuffs,
                        wallet: wallet,
                        modelContainer: modelContainer)
            }
        } catch SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
                PlatformWalletError.shieldedSpendUnconfirmed, TopUpError.secondLegCancelled {
            submittedUnconfirmed = true
            errorMessage = PossibleSendText.message
            DWLogger.log("Identity top-up: result unknown, source: \(source)")
            return nil
        } catch let error as TopUpError {
            if case .movedToPlatform(let secondLeg) = error {
                // The first leg moved the Dash to Platform. The top-up is
                // finished from there only when the second leg proved it
                // sent nothing; otherwise it may have credited the identity.
                movedToPlatform = true
                failureSentNothing = false
                failedAfterPossibleSend = !SpendFailureProof.sentNothing(secondLeg, afterSpendCall: secondLegCalled)
                errorMessage = failedAfterPossibleSend ? PossibleSendText.message : error.localizedDescription
                logFailure(secondLeg, source: source)
                return nil
            }
            noteFailure(error, source: source)
            errorMessage = PossibleSendText.failure(error.localizedDescription, sentNothing: failureSentNothing)
            return nil
        } catch let error as PlatformPaymentIdentityFundingPolicy.PlanningError {
            noteFailure(error, source: source)
            let text: String
            if case .insufficient(let required, let available) = error {
                text = String(localized: "Not enough funds in this balance: \((required / 1000).dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH needed, \((available / 1000).dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH available.",
                    comment: "DashPay › My profile › Top up credits: error. First %@ = the amount needed, second %@ = the amount available, in Dash.")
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
            } else {
                errorMessage = PossibleSendText.failure(error.localizedDescription, sentNothing: failureSentNothing)
            }
            return nil
        }
    }
}

// MARK: - IdentityCreditsTopUp

/// The identity top-up from Platform or Shielded credits, throwing. `IdentityTopUpViewModel` and the external send
/// call it after they have authenticated; it never prompts.
@MainActor
struct IdentityCreditsTopUp {
    /// Progress text of the shielded route's two steps.
    var stepChanged: (String) -> Void = { _ in }
    /// Called right before the first SDK spend call: from then on a failure proves nothing sent only by Rust's class
    /// (`SpendFailureProof`).
    var spendStarting: () -> Void = {}
    /// Called right before the shielded route's second leg, Platform → identity.
    var secondLegStarting: () -> Void = {}

    /// `destinationOwner` is the caller's reading of whose `identityId` is: the Top Up sheet proved it the wallet's,
    /// the new Send passes what its Confirm showed.
    func fromPlatform(
        identityId: Data,
        amountDuffs: UInt64,
        wallet: ManagedPlatformWallet,
        modelContainer: ModelContainer,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> UInt64 {
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        let candidates = try PlatformPaymentIdentityFundingPolicy.candidates(
            walletId: wallet.walletId,
            modelContainer: modelContainer)
        let inputs = try PlatformPaymentIdentityFundingPolicy.makeInputs(
            candidates: candidates,
            targetCredits: credits)
        // Signs on the running wallet's network (#1679).
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
            throw IdentityTopUpViewModel.TopUpError.walletChanged
        }
        // The SDK wrapper hands the FFI a non-owning handle to the signer, so
        // it must outlive the awaited call (dashpay/platform#5939).
        defer { withExtendedLifetime(signer) {} }
        spendStarting()
        return try await IdentityTopUpFromAddresses.recordedTopUp(
            wallet: wallet, identityId: identityId, inputs: inputs, destinationOwner: destinationOwner, signer: signer)
    }

    /// The privacy-default two-step: Shielded → own Platform address →
    /// identity credits.
    func fromShielded(
        identityId: Data,
        amountDuffs: UInt64,
        wallet: ManagedPlatformWallet,
        modelContainer: ModelContainer
    ) async throws -> UInt64 {
        guard let manager = SwiftDashSDKHost.shared.manager else {
            throw SwiftDashSDKContactsService.ServiceError.noWallet
        }
        guard let destination = PlatformAddressSyncCoordinator.shared
            .derivedAddresses.nextReceiveAddress?.address,
            !destination.isEmpty,
            let storageBytes = AddressTransformer.parseBech32mAddress(destination),
            storageBytes.count == 21 else {
            // Typed so the generic catch surfaces THIS message instead of
            // overwriting it with an unrelated one.
            throw IdentityTopUpViewModel.TopUpError.noPlatformReceiveAddress
        }
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff

        // Step 1: Orchard notes → own Platform address. `shieldedUnshield`
        // waits for proven execution, so the credits are on-chain at the
        // destination when it returns; the unshield's own fee comes from
        // the shielded side on top of `credits`.
        stepChanged(String(
            localized: "Step 1 of 2 — moving Dash out of your Shielded balance…",
            comment: "Identity top-up sheet — shielded route progress"))
        // The sync owner refuses a held source before the call (nothing sent) and hears the outcome on every path,
        // an error included (AC-10, AC-17).
        try await runShieldedSpend(walletId: wallet.walletId) {
            spendStarting()
            return try await manager.shieldedUnshield(
                walletId: wallet.walletId,
                resolver: MnemonicResolver(),
                account: 0,
                toPlatformAddress: destination,
                amount: credits)
        }

        // Step 2: claim the landed credits minus the policy's fee headroom
        // into the identity. The transition's fee is deducted from the
        // supplied credits; the unclaimed headroom stays at the address
        // (it is the wallet's own Platform balance, not lost).
        stepChanged(String(
            localized: "Step 2 of 2 — topping up your identity…",
            comment: "Identity top-up sheet — shielded route progress"))
        let claim = IdentityTopUpViewModel.suppliedCredits(amountDuffs: amountDuffs, source: .shielded)
        let input = ManagedPlatformWallet.IdentityAddressInput(
            addressType: storageBytes[storageBytes.startIndex],
            hash: Data(storageBytes.dropFirst()),
            credits: claim)
        let newBalance: UInt64
        do {
            try Self.requireActiveWallet(wallet, manages: identityId)
            guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
                throw IdentityTopUpViewModel.TopUpError.walletChanged
            }
            // Kept alive until the awaited top-up returned (dashpay/platform#5939).
            defer { withExtendedLifetime(signer) {} }
            secondLegStarting()
            // `requireActiveWallet` above proved the wallet manages it.
            newBalance = try await IdentityTopUpFromAddresses.recordedTopUp(
                wallet: wallet, identityId: identityId, inputs: [input],
                destinationOwner: .spendingWallet(wallet.walletId),
                signer: signer)
        } catch {
            // An ambiguous second leg may already have credited the identity.
            // Never suggest another top-up when its result is unknown.
            if case SDKError.stateTransitionResultUnconfirmed = error { throw error }
            if case PlatformWalletError.transactionBroadcastUnconfirmed = error { throw error }
            if case PlatformWalletError.shieldedSpendUnconfirmed = error { throw error }
            if error is CancellationError { throw IdentityTopUpViewModel.TopUpError.secondLegCancelled }
            throw IdentityTopUpViewModel.TopUpError.movedToPlatform(error)
        }
        Task { await PlatformAddressSyncCoordinator.shared.syncNow() }
        return newBalance
    }

    /// Refuses a top-up whose wallet is no longer the active one or does not
    /// manage the identity. `topUpIdentityFromAddresses` tops up any identity,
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
/// send (`CreditSendLedger`) for `wallet`, with the credits the inputs supply. Used by
/// `IdentityCreditsTopUp.fromPlatform` and by the second leg of `fromShielded`. The registration's top-ups from Platform
/// addresses (`DWIdentityRegistrationCoordinator`) call the SDK directly and are not recorded.
@MainActor
enum IdentityTopUpFromAddresses {
    static func recordedTopUp(
        wallet: ManagedPlatformWallet,
        identityId: Data,
        inputs: [ManagedPlatformWallet.IdentityAddressInput],
        destinationOwner: CreditSendDestinationOwner,
        signer: KeychainSigner
    ) async throws -> UInt64 {
        let credits = inputs.reduce(UInt64(0)) { total, input in
            let (sum, overflow) = total.addingReportingOverflow(input.credits)
            return overflow ? .max : sum
        }
        return try await recordedTopUp(
            spendingWalletId: wallet.walletId, identityId: identityId, amountCredits: credits,
            destinationOwner: destinationOwner, ledger: .live
        ) {
            try await wallet.topUpIdentityFromAddresses(
                identityId: identityId,
                inputs: inputs,
                addressSigner: signer)
        }
    }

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
                    if source == .shielded, let heldNote = viewModel.shieldedHeldNote {
                        // Why Top Up is disabled for a held Shielded balance (AC-17).
                        ShieldedHeldSourceNote(note: heldNote)
                    } else if source == .shielded {
                        Text(String(
                            localized: "Recommended: a two-step transfer through your own Platform address keeps your identity unlinked from your transparent coins.",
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

                HStack {
                    Text(String(localized: "Estimated fees", comment: "Identity top-up sheet — fee estimate line"))
                        .font(.system(size: 13))
                        .foregroundColor(.dash.secondaryText)
                    Spacer()
                    Text(estimatedFeeText)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.dash.primaryText)
                }
                .padding(.horizontal, 24)
                .padding(.top, 14)

                Text(String(localized: "Fees are taken from the amount; from Shielded, a small remainder may stay in your Platform balance.", comment: "Identity top-up sheet — fee note"))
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
                        VStack(spacing: 6) {
                            SwiftUI.ProgressView()
                            if let step = viewModel.stepLabel {
                                Text(step)
                                    .font(.system(size: 12))
                                    .foregroundColor(.dash.secondaryText)
                            }
                        }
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
                .disabled(!viewModel.canTopUp(from: source) || effectiveDuffs == nil)
                .opacity(!viewModel.canTopUp(from: source) || effectiveDuffs == nil ? 0.55 : 1)
                .padding(.horizontal, 20)
                .padding(.top, 20)

                // Why Top Up stays off after a top-up that may have gone out.
                if viewModel.mayHaveSent, !viewModel.isProcessing {
                    Text(PossibleSendText.message)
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
        guard let credits = IdentityTopUpViewModel.estimatedFeeCredits(source: source) else {
            // Shielded route with the unshield estimate unavailable: show no
            // number rather than one that omits the larger fee component.
            return "—"
        }
        let duffs = credits / 1000
        return String(localized: "~\(duffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH (≈ \(CurrencyExchanger.shared.fiatAmountString(for: duffs.dashAmount)))",
            comment: "DashPay: estimated network fee. First %@ = amount in Dash (e.g. 0.0001), second %@ = the same in local currency. ~ = about.")
    }

    private func confirm() {
        guard let amountDuffs = effectiveDuffs else { return }
        Task {
            if let newBalance = await viewModel.topUp(
                identityId: identityId,
                amountDuffs: amountDuffs,
                source: source) {
                onToppedUp(newBalance)
                dismiss()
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

/// Why a held Shielded balance cannot fund the top-up: the SCR-04 note, or nothing when Shielded is free.
struct ShieldedHeldSourceNote: View {
    let note: String?

    var body: some View {
        if let note {
            DashUIKit.SystemMessageView(
                title: note,
                icon: DashIcon.SystemMessage.timerSmall.source,
                backgroundColor: Color.dash.blueAlpha5)
        }
    }
}

#if DEBUG
#Preview("Held · pending") {
    ShieldedHeldSourceNote(note: ShieldedHoldReason.pending.heldBannerText)
        .padding(20)
}

#Preview("Held · updating") {
    ShieldedHeldSourceNote(note: ShieldedHoldReason.awaitingScan.heldBannerText)
        .padding(20)
}

#Preview("Not held") {
    ShieldedHeldSourceNote(note: nil)
        .padding(20)
}
#endif
