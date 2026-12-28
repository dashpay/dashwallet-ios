//
//  InternalTransferConfirmSheet.swift
//  DashWallet
//

import SwiftUI
import DashUIKit
import SwiftDashSDK

/// Confirmation half-sheet shown when the user taps `Continue` on the
/// Internal transfer screen.
///
/// It confirms and then gets out of the way: Confirm authenticates, hands the
/// transfer to `InternalTransferRunner`, which outlives this sheet, and the
/// host closes it. Progress, success and failure are no longer shown here —
/// waiting on a modal for a transfer that can take minutes was the thing being
/// removed. The runner announces the outcome wherever the user ended up.
///
/// The PIN prompt is the one thing that is NOT deferred: it is raised and
/// answered over this sheet, before the dismissal. Confirm is what the user
/// authorized, so the prompt belongs to the screen they tapped it on, not to
/// whatever they land on afterwards.
///
/// Drawing only: what the summary says and which privacy note applies are
/// `InternalTransferConfirmViewModel`'s.
struct InternalTransferConfirmSheet: View {

    @StateObject private var viewModel: InternalTransferConfirmViewModel

    /// Confirm is awaiting the PIN prompt. The prompt covers this sheet while
    /// it is up, so this is not about showing progress — it is what stops a
    /// second tap from queueing a second gate behind the first.
    @State private var isSubmitting = false

    var onCancel: () -> Void
    /// Called once the sheet is done with the user — the host closes the sheet
    /// and returns the user to the history. `true` when the transfer was
    /// authorized and handed off (it is still running: NOT a completion
    /// callback), `false` when the runner refused it and nothing was sent.
    var onSubmitted: (_ handedOff: Bool) -> Void
    var onPlatformShieldCapacityChanged: (UInt64?, Bool) -> Void

    init(
        route: InternalTransferRoute?,
        amountDuffsUnsigned: UInt64,
        creditsAmount: UInt64,
        fiatText: String,
        cost: TransferCost,
        coreToPlatformLockDuffs: UInt64? = nil,
        coreAssetLockFeeDuffs: UInt64? = nil,
        platformFeeLimitCredits: UInt64? = nil,
        shieldedQuote: ShieldedSpendQuote? = nil,
        isFullShieldedSweep: Bool = false,
        platformShieldAmountWasMax: Bool = false,
        coreShieldedDrain: CoreShieldedDrainConfirmation? = nil,
        identityTopUp: IdentityTopUpTransfer? = nil,
        identityWithdrawal: IdentityWithdrawalTransfer? = nil,
        onCancel: @escaping () -> Void,
        onSubmitted: @escaping (_ handedOff: Bool) -> Void,
        onPlatformShieldCapacityChanged: @escaping (UInt64?, Bool) -> Void
    ) {
        _viewModel = StateObject(wrappedValue: InternalTransferConfirmViewModel(
            route: route,
            identityTopUp: identityTopUp,
            identityWithdrawal: identityWithdrawal,
            amountDuffsUnsigned: amountDuffsUnsigned,
            creditsAmount: creditsAmount,
            fiatText: fiatText,
            cost: cost,
            coreToPlatformLockDuffs: coreToPlatformLockDuffs,
            coreAssetLockFeeDuffs: coreAssetLockFeeDuffs,
            platformFeeLimitCredits: platformFeeLimitCredits,
            shieldedQuote: shieldedQuote,
            isFullShieldedSweep: isFullShieldedSweep,
            platformShieldAmountWasMax: platformShieldAmountWasMax,
            coreShieldedDrain: coreShieldedDrain))
        self.onCancel = onCancel
        self.onSubmitted = onSubmitted
        self.onPlatformShieldCapacityChanged = onPlatformShieldCapacityChanged
    }

    var body: some View {
        // Grabber, title and background come from the design system rather
        // than being drawn here. `fillsHeight: true` because the host asks for
        // `selfSizing` measures the content instead of taking a detent: the
        // summary card is four fixed rows and the privacy note is a couple of
        // lines, so a `.large` sheet was mostly empty space. Nothing below may
        // grow greedily — no `Spacer`, no `maxHeight: .infinity` — or the
        // measurement expands to whatever the sheet was offered.
        DashUIKit.BottomSheet.selfSizing(
            title: String(localized: "Confirm", comment: "Payments › Internal transfer › Confirm sheet: sheet title, a verb: check and confirm the transfer."),
            showBackButton: .constant(false)
        ) {
            VStack(spacing: 0) {

                VStack(alignment: .leading, spacing: 20) {
                    // The design system's amount pair: the Dash figure with
                    // its logo, the converted value under it.
                    DashUIKit.SwapAmountView(
                        amount: viewModel.dashAmountText,
                        secondaryText: viewModel.fiatText,
                        showDashLogo: true)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)

                    TransferSummaryCard(summary: viewModel.summary)
                    if let feeDetails = viewModel.coreDrainFeeDetails {
                        Text(feeDetails).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let explanation = viewModel.coreDrainExplanation {
                        Text(explanation).font(.footnote).foregroundStyle(.secondary)
                    }

                    privacyTip
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

                HStack(spacing: 20) {
                    DashUIKit.DashButton(
                        text: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                        isEnabled: !isSubmitting,
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onCancel
                    )

                    DashUIKit.DashButton(
                        text: String(localized: "Confirm", comment: "Payments › Internal transfer › Confirm sheet: button, a verb: confirm and start the transfer."),
                        isEnabled: viewModel.canConfirm,
                        isLoading: isSubmitting,
                        fillsWidth: true,
                        size: .large,
                        style: .filledBlue,
                        action: submit
                    )
                }
                .padding(20)
            }
        }
        .onChange(of: viewModel.platformShieldCapacityChange) { _, change in
            guard let change else { return }
            onPlatformShieldCapacityChanged(
                change.maxShieldableCredits,
                change.submittedAmountWasMax)
        }
        // Over the asset-lock input limit: nothing was started, so the
        // summary stays for Confirm once the coins are combined.
        .coreCoinConsolidationSheet(check: $viewModel.coinConsolidationCheck)
    }

    /// Authorize, then leave — in that order.
    ///
    /// The sheet stays up for the PIN prompt and closes only once the gate has
    /// resolved. Closing first (which is what the hand-off originally did) put
    /// the prompt on the home screen the user had just been dropped onto,
    /// asking them to authorize something no longer on screen. Backing out of
    /// the prompt is not an error: the summary is simply still there.
    private func submit() {
        guard !isSubmitting else { return }
        isSubmitting = true
        Task {
            let result = await viewModel.confirm()
            isSubmitting = false
            switch result {
            case .handedOff: onSubmitted(true)
            case .refused: onSubmitted(false)
            case .staysOpen: break
            }
        }
    }

    @ViewBuilder
    private var privacyTip: some View {
        if let context = viewModel.privacyTipContext {
            TransferPrivacyTip(context: context)
        }
    }
}

#if DEBUG

/// The sheet owns its coordinator and `phase` is `private(set)`, so previews
/// can only reach the idle summary. The in-flight, success and failure bodies
/// are previewed through `ShieldedTransferStepList` and
/// `ShieldedSubmittedUnconfirmedView` below.
///
/// The fee and total rows are the screen's frozen figures rather than anything
/// the sheet prices, so a canvas passes a stand-in fee on top of the amount.
/// Confirm stays off on the Shielded samples: they carry no plan to run.
private func confirmSheetSample(
    route: InternalTransferRoute?,
    dash: Decimal = 0.5,
    feeDuffs: Int64 = 56_000,
    isFullShieldedSweep: Bool = false,
    identityTopUp: IdentityTopUpTransfer? = nil,
    identityWithdrawal: IdentityWithdrawalTransfer? = nil
) -> some View {
    let duffs = Int64(truncating: NSDecimalNumber(decimal: dash * 100_000_000))
    return InternalTransferConfirmSheet(
        route: route,
        amountDuffsUnsigned: UInt64(duffs),
        creditsAmount: UInt64(duffs) * 1000,
        fiatText: "$32.75",
        cost: .estimatedOnTop(amountDuffs: UInt64(duffs), feeCredits: UInt64(feeDuffs) * 1000),
        coreToPlatformLockDuffs: route == .coreToPlatform
            ? UInt64(duffs + feeDuffs) : nil,
        isFullShieldedSweep: isFullShieldedSweep,
        platformShieldAmountWasMax: false,
        identityTopUp: identityTopUp,
        identityWithdrawal: identityWithdrawal,
        onCancel: {},
        onSubmitted: { _ in },
        onPlatformShieldCapacityChanged: { _, _ in })
}

/// Identity destination funded from `source`.
private func identityConfirmSheetSample(source: ChainNetwork) -> some View {
    confirmSheetSample(
        route: nil,
        identityTopUp: IdentityTopUpTransfer(
            identityId: Data(repeating: 0x07, count: 32),
            source: source))
}

@available(iOS 17, *)
#Preview("Core → Platform") {
    confirmSheetSample(route: .coreToPlatform)
}

@available(iOS 17, *)
#Preview("Core → Shielded") {
    confirmSheetSample(route: .coreToShielded)
}

@available(iOS 17, *)
#Preview("Shielded → Core · sweep") {
    confirmSheetSample(route: .shieldedToCore, isFullShieldedSweep: true)
}

/// Identity destination from the Transparent balance — the linkability
/// warning replaces the route privacy tip and To reads "Identity".
@available(iOS 17, *)
#Preview("→ Identity · from Transparent") {
    identityConfirmSheetSample(source: .core)
}

@available(iOS 17, *)
#Preview("→ Identity · from Shielded") {
    identityConfirmSheetSample(source: .shielded)
}

private func withdrawalConfirmSheetSample(target: IdentityWithdrawalTarget) -> some View {
    confirmSheetSample(
        route: nil,
        identityWithdrawal: IdentityWithdrawalTransfer(
            identityId: Data(repeating: 0x07, count: 32),
            target: target))
}

/// Identity source: From reads "Identity".
@available(iOS 17, *)
#Preview("Identity → · Transparent") {
    withdrawalConfirmSheetSample(target: .transparent)
}

@available(iOS 17, *)
#Preview("Identity → · Platform") {
    withdrawalConfirmSheetSample(target: .platform)
}

@available(iOS 17, *)
#Preview("Dark") {
    confirmSheetSample(route: .coreToPlatform)
        .preferredColorScheme(.dark)
}

/// Presented the way the screen presents it — verifies the drag handle and the
/// `.large` detent, which the bare-content previews above can't show.
@available(iOS 17, *)
#Preview("As a sheet") {
    Color.dash.primaryBackground
        .ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            confirmSheetSample(route: .coreToPlatform)
                .presentationDetents([.large])
                .presentationDragIndicator(.hidden)
        }
}

#endif
