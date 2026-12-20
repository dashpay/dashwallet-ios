//
//  InternalTransferScreen.swift
//  DashWallet
//

import SwiftUI
import DashUIKit

/// Immutable values the user saw when tapping Continue. Async balance/preflight
/// refreshes may keep updating the form underneath the sheet, but they must not
/// rewrite the amount already presented for confirmation.
private struct InternalTransferConfirmation: Identifiable {
    let id = UUID()
    /// Balance-to-balance route; `nil` exactly when one of the identity
    /// transfers below is set.
    let route: InternalTransferRoute?
    let dashDuffs: Int64
    let amountDuffsUnsigned: UInt64
    let creditsAmount: UInt64
    let fiatText: String
    let networkFeeCredits: UInt64?
    let totalDuffs: Int64?
    let coreToPlatformLockDuffs: UInt64?
    /// Core-funded routes: the asset lock's miner fee the sheet shows, which
    /// the SDK takes as the lock's fee ceiling.
    let coreAssetLockFeeDuffs: UInt64?
    let isFullShieldedSweep: Bool
    let platformShieldAmountWasMax: Bool
    let coreShieldedDrain: CoreShieldedDrainConfirmation?
    /// Identity-destination submission: the top-up the confirm sheet runs
    /// instead of a route.
    let identityTopUp: IdentityTopUpTransfer?
    /// Identity-source submission: the withdrawal the confirm sheet runs
    /// instead of a route. Mutually exclusive with `identityTopUp`.
    let identityWithdrawal: IdentityWithdrawalTransfer?
}

struct InternalTransferScreen: View {
    @ObservedObject var viewModel: InternalTransferViewModel

    /// Invoked once the confirm sheet has handed the transfer to the runner.
    /// The transfer is still running — the hosting controller closes this
    /// screen and returns to the history, where the outcome shows up.
    var onCompleted: () -> Void = {}

    /// False when embedded under a host that renders its own title
    /// (the balance-row receive sheet) — hides the built-in header.
    var showsHeader: Bool = true

    /// Draws the design system's navigation bar with a back button above the
    /// title. `nil` for the embedded variants, which sit under the host's own
    /// chrome. The host hides the UIKit bar and passes the pop through here,
    /// so the back button is `DashUIKit`'s rather than the system's.
    var onBack: (() -> Void)? = nil

    /// Receive-sheet variant: fixes the destination card (the balance being
    /// received into) at the bottom, turns the rows above it into the
    /// source picker, and hides the swap badge. `nil` = the standard
    /// swappable transfer screen.
    var receiveInto: ChainNetwork? = nil

    /// Send-sheet variant (the balance-row out arrows): fixes the source
    /// card (the balance being sent from) at the top, turns the rows below
    /// it into the destination picker, and hides the swap badge. Takes
    /// precedence over `receiveInto`.
    var sendFrom: ChainNetwork? = nil

    @State private var confirmation: InternalTransferConfirmation?

    /// Set when Confirm handed the transfer off, consumed by the sheet's
    /// `onDismiss`. Leaving the screen is what closes it, and doing that in the
    /// same turn as `confirmation = nil` ran the sheet's dismissal and the
    /// screen's own over each other — which is what read as being yanked out
    /// the moment the PIN was accepted. One animation at a time instead.
    @State private var leavesAfterConfirmation = false

    var body: some View {
        VStack(spacing: 0) {
            if let onBack {
                DashUIKit.NavigationBar(
                    leading: { DashUIKit.NavigationBarElement.back.button(action: onBack) })
            }

            if showsHeader {
                header
                    .padding(.horizontal, 20)
                    .padding(.top, onBack == nil ? 10 : 0)
            }

            // Scrollable so the keypad and action button stay fully on
            // screen when vertical space is tight — embedded in the
            // balance-row receive sheet the host's header + hero selector
            // eat ~110pt the standalone layout has to spare. When the
            // content fits (standalone), this behaves like the old
            // fixed layout: top-aligned content, keypad pinned below.
            //
            // The reader is what gives that content a viewport height to fill,
            // so the preview can sit in the middle of the free space below the
            // cards instead of hanging off them.
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        amountRow
                            // Its own height, not a share of the slack.
                            // `EnterAmountView` draws the figure inside a
                            // `maxHeight: .infinity` frame, so in a stack that
                            // has room to give it is flexible — and a `Spacer`
                            // does not beat it, it splits with it. That is why
                            // the amount still drifted down the screen with the
                            // spacer already in place: both were taking half
                            // each. `fixedSize` proposes its ideal height and
                            // leaves every remaining point to the spacer.
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 20)
                            .padding(.top, showsHeader ? 10 : 0)

                        TransferEndpointCards(
                            viewModel: viewModel,
                            sendFrom: sendFrom,
                            receiveInto: receiveInto
                        )
                        .padding(.horizontal, 20)

                        if let pendingText = viewModel.pendingBannerText {
                            DashUIKit.SystemMessageView(
                                title: pendingText,
                                icon: DashIcon.SystemMessage.timerSmall.source,
                                backgroundColor: Color.dash.blueAlpha5
                            )
                            .padding(.horizontal, 20)
                        }

                        if let completion = viewModel.coreDrainCompletionNotice {
                            Text(completion)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 20)
                        }
                        if let estimateNotice = viewModel.coreDrainEstimateNotice {
                            Text(estimateNotice)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 20)
                        }
                        if let action = viewModel.coreDrainActionTitle {
                            Button(action) { viewModel.performCoreDrainAction() }
                                .disabled(viewModel.isCoreDrainLoading)
                        }
                        // Sits under the cards, not in the middle of the gap
                        // above the keypad: a spacer on each side used to split
                        // the slack evenly, which floated the line away from
                        // the form it belongs to. 20pt from the cards — the
                        // stack's own 16 plus 4. An error takes the preview's
                        // place; the amount row carries only the fiat figure.
                        if let message = viewModel.amountValidationMessage {
                            Text(message)
                                .dashFont(.caption1)
                                .foregroundColor(Color.dash.errorText)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 4)
                                .padding(.horizontal, 20)
                        } else if viewModel.canShowTransferPreview {
                            TransferPreview(amountFormatted: viewModel.dashAmountFormatted)
                                .padding(.top, 4)
                                .padding(.horizontal, 20)
                        }
                    }
                    // Fill the viewport and pin the content to its top, so a
                    // form shorter than the screen sits under the selector
                    // instead of centring itself in the scroll view. Taller
                    // content exceeds the minimum and scrolls as before.
                    .frame(minHeight: proxy.size.height, alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize)
            }

            keyboardSection
        }
        .background(Color.dash.primaryBackground)
        // Over the keypad rather than inline above it: the gate is about the
        // whole screen being unusable, not about the amount that was typed.
        .conditionToast(
            isVisible: viewModel.isBlockedBySync,
            style: .loading,
            message: String(
                localized: "Wait until the chain is fully synced to make transfers",
                comment: "Transfer blocked during a restored wallet's initial sync"))
        .sheet(item: $confirmation, onDismiss: {
            guard leavesAfterConfirmation else { return }
            leavesAfterConfirmation = false
            onCompleted()
        }) { submission in
            InternalTransferConfirmSheet(
                route: submission.route,
                dashDuffs: submission.dashDuffs,
                amountDuffsUnsigned: submission.amountDuffsUnsigned,
                creditsAmount: submission.creditsAmount,
                fiatText: submission.fiatText,
                networkFeeCredits: submission.networkFeeCredits,
                totalDuffs: submission.totalDuffs,
                coreToPlatformLockDuffs: submission.coreToPlatformLockDuffs,
                coreAssetLockFeeDuffs: submission.coreAssetLockFeeDuffs,
                isFullShieldedSweep: submission.isFullShieldedSweep,
                platformShieldAmountWasMax: submission.platformShieldAmountWasMax,
                coreShieldedDrain: submission.coreShieldedDrain,
                identityTopUp: submission.identityTopUp,
                identityWithdrawal: submission.identityWithdrawal,
                onCancel: { confirmation = nil },
                onSubmitted: { handedOff in
                    if handedOff { viewModel.transferWasHandedOff() }
                    leavesAfterConfirmation = true
                    confirmation = nil
                },
                onPlatformShieldCapacityChanged: { maxCredits, amountWasMax in
                    confirmation = nil
                    viewModel.handlePlatformShieldCapacityChanged(
                        maxShieldableCredits: maxCredits,
                        submittedAmountWasMax: amountWasMax)
                })
                // No detent here: the sheet is `BottomSheet.selfSizing`, which
                // sets its own from the measured content, and draws its own
                // grabber.
        }
    }

    // MARK: - Header

    private var header: some View {
        Text(String(localized: "Internal transfer", comment: ""))
            .font(.system(size: 24, weight: .bold))
            .foregroundColor(.dash.primaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Amount row

    private var amountRow: some View {
        EnterAmountView(
            primaryAmount: dashAmountText,
            secondaryAmount: fiatAmountText,
            primaryCurrency: .dash,
            secondaryCurrency: .fiat(viewModel.fiatCurrencyCode),
            isPrimarySelected: isDashInputSelected,
            currencyCodes: amountCurrencyCodes,
            selectedCurrencyCode: selectedAmountCurrencyCode,
            // No Max toward Identity: `route` is a stale balance pair while
            // the destination overlay is on, so `fillMaxFromWallet` has no
            // ceiling to compute — and emptying a whole balance into credits
            // is not an action to invite. The profile sheet's top-up offers
            // none either. Max FROM the identity is a different matter: the
            // fee reserve is a fixed bound, so that branch does resolve.
            //
            // TODO(identity-max): price a top-up ceiling per funding source
            // and offer Max here too.
            //
            // A held Shielded source offers no Max either.
            onMax: viewModel.isRouteMaxEnabled ? { viewModel.fillMaxFromWallet() } : nil,
            onSwap: toggleAmountUnit,
            onCurrencyTap: toggleAmountUnit,
            onSelectInputType: selectAmountCurrency
        )
    }

    // MARK: - Keyboard

    private var keyboardSection: some View {
        HardwareNumericKeyboardView(
            value: keypadBinding,
            showDecimalSeparator: true,
            actionButtonText: String(localized: "Continue", comment: ""),
            actionEnabled: viewModel.canContinue,
            inProgress: viewModel.isCoreDrainLoading,
            actionHandler: presentConfirmation
        )
    }

    private func presentConfirmation() {
        guard viewModel.canContinue else { return }
        // Either identity side: no route describes it — the sheet runs the
        // identity transfer captured here instead.
        let identityTopUp = viewModel.identityTopUpTransfer
        let identityWithdrawal = viewModel.identityWithdrawalTransfer
        let isIdentityTransfer = identityTopUp != nil || identityWithdrawal != nil
        // One coin read for the fee rows and the fee ceiling.
        confirmation = viewModel.withOneCoinSnapshot {
            InternalTransferConfirmation(
                route: isIdentityTransfer ? nil : viewModel.route,
                dashDuffs: viewModel.dashDuffs,
                amountDuffsUnsigned: viewModel.dashDuffsUnsigned,
                creditsAmount: viewModel.creditsPreview,
                fiatText: viewModel.fiatAmountString,
                networkFeeCredits: viewModel.confirmNetworkFeeCredits,
                totalDuffs: viewModel.confirmTotalDuffs,
                coreToPlatformLockDuffs: viewModel.coreToPlatformLockValueDuffs,
                coreAssetLockFeeDuffs: viewModel.coreAssetLockFeeDuffs,
                isFullShieldedSweep: viewModel.isFullShieldedSweep,
                platformShieldAmountWasMax: viewModel.platformShieldAmountWasMax,
                coreShieldedDrain: viewModel.coreShieldedDrainConfirmation,
                identityTopUp: identityTopUp,
                identityWithdrawal: identityWithdrawal)
        }
    }

    // MARK: - From / To cards

    // MARK: - Helpers

    private var isDashInputSelected: Bool {
        viewModel.unit == .dash
    }

    private var dashAmountText: String {
        if let amount = viewModel.coreDrainDashDisplay { return amount }
        switch viewModel.unit {
        case .dash:
            return keypadBinding.wrappedValue
        case .fiat:
            guard viewModel.parsedDashAmount > 0 else { return "" }
            return InternalTransferViewModel.formatTyped(
                viewModel.parsedDashAmount,
                fractionDigits: 8)
        }
    }

    private var fiatAmountText: String {
        if let amount = viewModel.coreDrainFiatDisplay { return amount }
        switch viewModel.unit {
        case .dash:
            guard viewModel.parsedDashAmount > 0,
                  let fiatAmount = try? CurrencyExchanger.shared.convertDash(
                    amount: viewModel.parsedDashAmount,
                    to: viewModel.fiatCurrencyCode)
            else { return "" }
            return InternalTransferViewModel.formatTyped(
                fiatAmount,
                fractionDigits: 2)
        case .fiat:
            return keypadBinding.wrappedValue
        }
    }

    private var amountCurrencyCodes: [String] {
        ["DASH", viewModel.fiatCurrencyCode]
    }

    private var selectedAmountCurrencyCode: String {
        isDashInputSelected ? "DASH" : viewModel.fiatCurrencyCode
    }

    private func toggleAmountUnit() {
        viewModel.unit = isDashInputSelected ? .fiat : .dash
    }

    private func selectAmountCurrency(_ currencyCode: String) {
        viewModel.unit = currencyCode.caseInsensitiveCompare("DASH") == .orderedSame ? .dash : .fiat
    }

    private var keypadBinding: Binding<String> {
        Binding(
            get: { viewModel.amountText == "0" ? "" : viewModel.amountText },
            set: { newValue in
                if newValue.isEmpty {
                    viewModel.amountText = "0"
                // Shorter text always passes: a unit switch can leave more decimals than
                // the new unit allows, and refusing backspace would lock the field.
                } else if newValue.count < viewModel.amountText.count
                    || InternalTransferViewModel.typedTextFitsPrecision(newValue, unit: viewModel.unit) {
                    viewModel.amountText = newValue
                }
            })
    }
}

#if DEBUG

/// Previews run without a wallet, so anything the SDK has to price is
/// unavailable: the pool-fee routes (`.coreToShielded`) and the shielded
/// reverse routes render their "fee unavailable" validation note instead of an
/// enabled Continue. `.core → .platform` needs no estimate, so that pair is the
/// default here and the one to use when previewing an enabled action button.
@MainActor
private func transferScreenSample(
    source: ChainNetwork = .core,
    target: ChainNetwork = .platform,
    identityDestination: Bool = false,
    amountText: String = "0",
    sendFrom: ChainNetwork? = nil,
    receiveInto: ChainNetwork? = nil,
    showsHeader: Bool = true,
    isChainSynced: Bool = true,
    isResyncingWallet: Bool = false
) -> some View {
    InternalTransferScreen(
        viewModel: .makeForPreview(
            source: source,
            target: target,
            sendFrom: sendFrom,
            receiveInto: receiveInto,
            identityDestination: identityDestination,
            amountText: amountText,
            isChainSynced: isChainSynced,
            isResyncingWallet: isResyncingWallet),
        showsHeader: showsHeader,
        receiveInto: receiveInto,
        sendFrom: sendFrom)
}

@available(iOS 17, *)
#Preview("Standalone · empty") {
    transferScreenSample()
}

/// Amount entered and affordable: the "You will transfer" line appears and
/// Continue is enabled.
@available(iOS 17, *)
#Preview("Standalone · valid amount") {
    transferScreenSample(amountText: "0.5")
}

/// Above the 2.45 DASH preview balance — the inline insufficient-balance note
/// replaces the transfer preview and Continue stays disabled.
@available(iOS 17, *)
#Preview("Standalone · over balance") {
    transferScreenSample(amountText: "9.5")
}

/// Identity destination: the To card pins the identity (no swap badge, no
/// Max), and a valid amount enables Continue — the Core source needs no SDK
/// fee estimate.
@available(iOS 17, *)
#Preview("Standalone · to Identity") {
    transferScreenSample(identityDestination: true, amountText: "0.05")
}

/// Below the top-up executor's 0.01 DASH floor — the inline note names the
/// minimum and Continue stays disabled.
@available(iOS 17, *)
#Preview("To Identity · below minimum") {
    transferScreenSample(identityDestination: true, amountText: "0.005")
}

/// The gate needs BOTH halves — the restore marker and an unfinished sync.
/// With only one it never appears, which is what this preview used to show.
@available(iOS 17, *)
#Preview("Sync gate") {
    transferScreenSample(
        amountText: "0.5",
        isChainSynced: false,
        isResyncingWallet: true)
}

/// Same unfinished sync, but the wallet was not restored — nothing is blocked,
/// and Continue stays live.
@available(iOS 17, *)
#Preview("Syncing · not restored") {
    transferScreenSample(amountText: "0.5", isChainSynced: false)
}

/// The gate covers the Core-funded routes only: a shielded source transfers
/// during the same sync.
@available(iOS 17, *)
#Preview("Sync gate · shielded source") {
    transferScreenSample(
        source: .shielded,
        target: .core,
        amountText: "0.1",
        isChainSynced: false,
        isResyncingWallet: true)
}

/// A transfer holds Shielded: its card says «Syncing» with no amount, the note says the balances are updating,
/// and neither Max nor Continue is offered.
@available(iOS 17, *)
#Preview("Shielded held") {
    InternalTransferScreen(
        viewModel: .makeForPreview(
            source: .shielded, target: .core, amountText: "0.1",
            shieldedHolds: ShieldedHoldState(
                held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: Date(timeIntervalSince1970: 1_800_000_000))],
                shieldedReconciling: false)))
}

/// The transfer that holds Shielded has no settled outcome yet: the note says it is still confirming.
@available(iOS 17, *)
#Preview("Shielded held · pending") {
    InternalTransferScreen(
        viewModel: .makeForPreview(
            source: .shielded, target: .core, amountText: "0.1",
            shieldedHolds: ShieldedHoldState(
                held: [0: ShieldedBalanceHold(reason: .pending, since: Date(timeIntervalSince1970: 1_800_000_000))],
                shieldedReconciling: false)))
}

/// Send-sheet embedding: source pinned, host draws its own title.
@available(iOS 17, *)
#Preview("Send sheet · no header") {
    transferScreenSample(
        source: .core,
        amountText: "0.5",
        sendFrom: .core,
        showsHeader: false)
}

/// Receive-sheet embedding: destination pinned at the bottom.
@available(iOS 17, *)
#Preview("Receive sheet · no header") {
    transferScreenSample(
        source: .core,
        target: .platform,
        amountText: "0.5",
        receiveInto: .platform,
        showsHeader: false)
}

@available(iOS 17, *)
#Preview("Dark") {
    transferScreenSample(amountText: "0.5")
        .preferredColorScheme(.dark)
}

/// The form scrolls above the pinned keypad — at accessibility sizes the
/// action button must stay reachable rather than being pushed off screen.
@available(iOS 17, *)
#Preview("Large type") {
    transferScreenSample(amountText: "0.5")
        .environment(\.dynamicTypeSize, .accessibility1)
}

#endif
