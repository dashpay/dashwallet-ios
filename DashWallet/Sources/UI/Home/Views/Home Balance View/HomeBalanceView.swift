//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import SwiftUI
import DashUIKit

// MARK: - HomeBalanceViewState

enum HomeBalanceViewState: Int {
    case `default`
    case syncing
}

// MARK: - HomeBalanceView

/// Home header: the hero waits for the transparent balance, then sums the known
/// balances. Each balance has a row with its fiat value; missing amounts stay
/// unavailable and label an otherwise known total partial. The identity's private
/// balance is in the total without a row: More shows it.
/// Advanced mode controls whether Platform credits are included.
///
/// The rows are a readout, not a control surface. They used to carry an
/// in/out arrow pair opening the pinned receive/send sheets; the transfer
/// routes those reached are all on the payments tab, and a second, denser
/// entry to them on the balance header was two taps the header did not need.
struct HomeBalanceView: View {
    @ObservedObject var viewModel: BalanceModel
    @ObservedObject private var platformSync = PlatformAddressSyncCoordinator.shared
    @ObservedObject private var shieldedSync = ShieldedSyncMonitor.shared
    @ObservedObject private var identityShielded = PlatformAddressSyncCoordinator.shared.identityShielded
    @State private var opacity: Double = 0.3
    var onLongPress: () -> Void
    /// Tap on a row: opens the what-is-this-balance info sheet.
    var onInfo: (ChainNetwork) -> Void = { _ in }
    /// Advanced mode includes Platform credits even before sync starts.
    /// Unavailable amounts use a placeholder until their local read succeeds.
    var showsPlatformBalance: Bool = true

    // Header nav-bar (SB-11) inputs, threaded in by HomeView from the same
    // app-owned identity snapshot the UIKit nav-bar avatar reads. A nil
    // `username` hides the leading row (no registered identity). These are
    // plain values so the view stays dumb; only the DASHPAY nav bar below
    // reads them.
    var username: String? = nil
    var avatarURL: String? = nil
    var identitySeed: Data = Data()
    var hasUnreadNotifications: Bool = false
    var onProfileTap: () -> Void = {}
    var onNotificationsTap: () -> Void = {}
    /// The onboarding carousel's demo wallet: show the fixed demo amounts
    /// and US dollar values instead of the (absent) wallet's.
    var isOnboardingDemo: Bool = false

    private var balance: HomeBalancePresentation {
        if isOnboardingDemo {
            return HomeBalancePresentation(
                transparentDuffs: OnboardingDemoFixtures.coreDuffs,
                platformState: .unavailable,
                shieldedCredits: OnboardingDemoFixtures.shieldedDuffs * 1_000,
                showsPlatformBalance: false)
        }
        return HomeBalancePresentation(
            transparentDuffs: viewModel.value,
            platformState: platformSync.platformBalanceState,
            shieldedCredits: platformSync.shieldedBalanceState.credits,
            shieldedHeldCredits: platformSync.shieldedHeldCredits,
            showsPlatformBalance: showsPlatformBalance,
            platformMayMissCredits: platformSync.platformBalanceMayMissCredits,
            identityShielded: .init(identityShielded.state))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Home nav bar (avatar/username · Dash logo · notifications).
            // DashPay-only: the leading row and the bell are identity
            // features, so the whole bar is compiled out of the non-DashPay
            // build.
            #if DASHPAY
            DashUIKit.NavigationBar(
                leading: { navLeading },
                central: { dashLogo },
                trailing: { notificationButton }
            )
            #endif

            if let badgeText = viewModel.networkBadgeText {
                networkBadge(badgeText)
            }

            ZStack {
                if !isOnboardingDemo && !viewModel.isBalanceHidden && viewModel.state == .syncing {
                    Text(String(localized: "Syncing Balance", comment: "Home › balance: label under the balance while the wallet syncs with the network."))
                        .font(.caption)
                        .foregroundColor(Color.dash.whiteText)
                        .opacity(opacity)
                        .onAppear {
                            withAnimation(
                                .easeInOut(duration: 0.8)
                                    .repeatForever(autoreverses: true)
                            ) {
                                opacity = 0.7
                            }
                        }
                }
            }
            .frame(height: 15)

            ZStack {
                if viewModel.isBalanceHidden {
                    Image(systemName: "eye.slash.fill")
                        .foregroundColor(Color.dash.whiteText)
                        .padding(10)
                        .background(
                            Circle()
                                .fill(Color.dash.black.opacity(0.2))
                        )
                        .frame(width: 58, height: 58)
                } else {
                    VStack(spacing: 0) {
                        if let totalDuffs = balance.totalDuffs {
                            DashAmount(amount: Int64(totalDuffs), font: .largeTitle, dashSymbolFactor: 0.7, showDirection: false)
                                .foregroundColor(Color.dash.whiteText)
                            Text(fiatString(forDuffs: totalDuffs))
                                .font(.subhead)
                                .foregroundColor(Color.dash.whiteText)
                            if balance.isPartial {
                                Text(String(localized: "Known balance",
                                    comment: "Home › balance: label under the total when some balances could not be loaded, so the total counts only the known ones."))
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.7))
                            }
                        } else {
                            Text(verbatim: "—")
                                .font(.largeTitle)
                                .foregroundColor(Color.dash.whiteText)
                            Text(String(localized: "Balance unavailable",
                                comment: "Home › balance: text under a dash when the wallet balance cannot be shown (it was not loaded yet)."))
                                .font(.subhead)
                                .foregroundColor(Color.dash.whiteText)
                        }

                        ZStack {
                            if viewModel.shouldShowTapToHideBalance {
                                Text(String(localized: "Tap to hide balance", comment: "Home › balance: hint under the balance; tapping the balance hides it."))
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.5))
                            }
                        }
                        .frame(height: 12)
                        .padding(.top, 8)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .background(Color.navigationBarColor)
            .animation(.easeInOut(duration: 0.3), value: viewModel.isBalanceHidden)
            .onTapGesture {
                viewModel.toggleBalanceVisibility()
            }
            .onLongPressGesture {
                onLongPress()
            }

            if !viewModel.isBalanceHidden {
                breakdownCard
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
            }
        }
        .onAppear {
            viewModel.reloadBalance()
        }
        .onDisappear {
            viewModel.hideBalanceIfNeeded()
        }
    }

    #if DASHPAY
    /// Leading slot: the persistent username entry point. Empty (the nav bar
    /// keeps its layout) until an identity with a username is registered.
    @ViewBuilder
    private var navLeading: some View {
        if let username {
            HomeUsernameRow(
                username: username,
                avatarURL: avatarURL,
                identitySeed: identitySeed,
                onTap: onProfileTap)
        }
    }

    /// Central slot: the full Dash wordmark. `logo` is the blue-on-transparent
    /// wordmark asset; rendered as a template so it reads white on the blue
    /// header, per the design-system nav bar. Height 22 matches the spec.
    private var dashLogo: some View {
        Image("logo")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(height: 22)
            .foregroundColor(Color.dash.whiteText)
            .accessibilityLabel(Text(verbatim: "Dash"))
    }

    /// Trailing slot: bell in a translucent circle (spec: 34pt circle,
    /// white/alpha-20 fill). Reuses the app's white bell assets;
    /// `icon_bell_active` carries the unread indicator, so it renders as-is
    /// while the plain bell is tinted white.
    private var notificationButton: some View {
        Button(action: onNotificationsTap) {
            Image(hasUnreadNotifications ? "icon_bell_active" : "icon_bell")
                .renderingMode(hasUnreadNotifications ? .original : .template)
                .resizable()
                .scaledToFit()
                .frame(width: 15, height: 18)
                .foregroundColor(Color.dash.whiteText)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.dash.white.opacity(0.2)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(String(localized: "Notifications", comment: "Home: VoiceOver label of the bell button that opens the DashPay notifications. A noun, plural.")))
    }
    #endif

    private var breakdownCard: some View {
        VStack(spacing: 0) {
            // Titles from `balanceName` rather than spelled out here: simple
            // mode calls the Core balance "Dash Wallet", and that decision
            // belongs in one place.
            balanceRow(
                icon: "wallet.pass",
                title: ChainNetwork.core.balanceName,
                duffs: balance.transparentDuffs,
                infoAction: { onInfo(.core) })
            if balance.showsPlatformBalance {
                rowDivider
                balanceRow(
                    icon: "cloud",
                    title: ChainNetwork.platform.balanceName,
                    duffs: balance.platformDuffs,
                    note: balance.platformNoteText,
                    infoAction: { onInfo(.platform) })
            }
            rowDivider
            balanceRow(
                icon: "shield",
                title: ChainNetwork.shielded.balanceName,
                duffs: balance.shieldedDuffs,
                isSyncing: !isOnboardingDemo
                    && (shieldedSync.isSyncing || platformSync.isShieldedBalanceReconciling),
                note: balance.shieldedHeldText,
                infoAction: { onInfo(.shielded) })
        }
        .padding(.horizontal, 12)
        .background(Color.dash.white.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    /// Unmissable "these are not real funds" marker while the wallet runs
    /// on a test network (TESTNET/DEVNET/LOCAL).
    private func networkBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .bold))
            .kerning(1.2)
            .foregroundColor(Color.dash.whiteText)
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color.orange.opacity(0.9)))
    }

    private func fiatString(forDuffs duffs: UInt64) -> String {
        isOnboardingDemo
            ? OnboardingDemoFixtures.usdString(duffs: Int64(clamping: duffs))
            : viewModel.fiatString(forDuffs: duffs)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.dash.white.opacity(0.18))
            .frame(height: 0.5)
    }

    private func balanceRow(
        icon: String,
        title: String,
        duffs: UInt64?,
        isSyncing: Bool = false,
        note: String? = nil,
        infoAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                // Decorative: the title names the row. Unhidden, VoiceOver reads the symbol's own
                // name ("Mostly Cloudy" for `cloud`).
                Image(systemName: icon)
                    .font(.system(size: 15))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.footnote)
                            .fontWeight(.medium)
                            .foregroundColor(Color.dash.whiteText)
                        if isSyncing {
                            SwiftUI.ProgressView()
                                .scaleEffect(0.7)
                                .tint(Color.dash.whiteText)
                                .accessibilityHidden(true)
                        }
                    }
                    Text(
                        isSyncing
                            ? String(localized: "Syncing",
                                comment: "Status while the wallet or a service syncs with the network (Home sync status, balances, Buy & Sell services). Present participle.")
                            : duffs.map { fiatString(forDuffs: $0) }
                                ?? String(localized: "Balance unavailable",
                                    comment: "Home › Shielded balance: shown in place of the local-currency amount when the balance is not known.")
                    )
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.7))
                    if let note {
                        Text(note)
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.7))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 8)
                if let duffs {
                    DashAmount(amount: Int64(duffs), font: .footnote, dashSymbolFactor: 0.8, showDirection: false)
                        .foregroundColor(Color.dash.whiteText)
                } else {
                    Text(verbatim: "—").foregroundColor(Color.dash.whiteText)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { infoAction() }
        }
        .padding(.vertical, 9)
    }

}
