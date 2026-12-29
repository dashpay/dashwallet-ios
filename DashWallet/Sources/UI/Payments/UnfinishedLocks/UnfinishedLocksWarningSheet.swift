//
//  UnfinishedLocksWarningSheet.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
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

import DashUIKit
import SwiftDashSDK
import SwiftUI

/// The sheet a payment refused beside unfinished asset locks opens. Draws the
/// ViewModel's rows; Close stays available while a Finish runs, since it can
/// wait for the lock's proof without a deadline and leaving does not stop it.
struct UnfinishedLocksWarningSheet: View {
    @StateObject private var viewModel: UnfinishedLocksWarningViewModel
    private let onClose: () -> Void

    init(viewModel: @autoclosure @escaping () -> UnfinishedLocksWarningViewModel, onClose: @escaping () -> Void) {
        _viewModel = StateObject(wrappedValue: viewModel())
        self.onClose = onClose
    }

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: viewModel.title,
            showBackButton: .constant(false),
            showsCloseButton: false,
            onClose: onClose,
            content: { CappedSheetBody { sheetBody } })
            .task { await viewModel.watch() }
    }

    private var sheetBody: some View {
        VStack(spacing: 16) {
            Text(viewModel.consequence)
                .dashFont(.subhead)
                .foregroundStyle(Color.dash.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("unfinished_locks_consequence")
            if viewModel.hasRead {
                VStack(spacing: 12) {
                    ForEach(viewModel.rows) { row($0) }
                }
            } else {
                SwiftUI.ProgressView()
            }
            if let info = viewModel.infoMessage {
                DashUIKit.SystemMessageView(
                    title: info,
                    icon: DashIcon.SystemMessage.infoRectSmall.source,
                    backgroundColor: Color.dash.blueAlpha5)
                    .accessibilityIdentifier("unfinished_locks_info")
            }
            if let error = viewModel.errorMessage {
                DashUIKit.SystemMessageView(title: error, backgroundColor: Color.dash.redAlpha5)
                    .accessibilityIdentifier("unfinished_locks_error")
            }
            buttons
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private func row(_ row: UnfinishedLocksWarningViewModel.Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                if let purpose = viewModel.purpose(of: row) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(purpose)
                            .dashFont(.subheadMedium)
                            .foregroundStyle(Color.dash.primaryText)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        if let amount = viewModel.amountDuffs(of: row) {
                            DashUIKit.DashAmount(amount: amount, sign: .none, maximumFractionDigits: 8)
                        }
                    }
                }
                Text(viewModel.status(of: row))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(String(localized: "Transaction \(viewModel.transaction(of: row))",
                            comment: "Unfinished earlier payment warning: line that names the earlier payment's transaction. %@ = its shortened id."))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.tertiaryText)
            }
            .accessibilityElement(children: .combine)
            if row.step == .finish {
                DashUIKit.DashButton(
                    text: String(localized: "Finish", comment: "Unfinished earlier payment warning: button, a verb: finish this earlier payment now instead of paying again."),
                    isEnabled: viewModel.activity == nil,
                    isLoading: viewModel.activity == .finishing(row.outPoint),
                    fillsWidth: true,
                    size: .medium,
                    style: .filledBlue,
                    action: { Task { await viewModel.finish(row) } })
                    .accessibilityIdentifier("unfinished_locks_finish")
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(DashUIKit.MenuViewModifier())
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            DashUIKit.DashButton(
                text: String(localized: "Close", comment: "Unfinished earlier payment warning: button, a verb: closes the sheet and leaves everything as it is."),
                fillsWidth: true,
                size: .large,
                style: .tintedGray,
                action: onClose)
                .accessibilityIdentifier("unfinished_locks_close")
            DashUIKit.DashButton(
                text: String(localized: "Pay anyway", comment: "Unfinished earlier payment warning: button, a verb: make the new payment although the earlier one may still go through."),
                isEnabled: viewModel.hasRead && viewModel.activity == nil,
                isLoading: viewModel.activity == .paying,
                fillsWidth: true,
                size: .large,
                style: .tintedBlue,
                action: { Task { await viewModel.payAnyway() } })
                .accessibilityIdentifier("unfinished_locks_pay_anyway")
        }
    }
}

extension View {
    /// Presents `UnfinishedLocksWarningSheet` for `refusal` while it is set.
    ///
    /// `payAgain` starts the refused payment as a new one, and
    /// `finishRegistration` a registration that resumes the given lock; both
    /// run once the sheet is gone, because they ask for the PIN. `onClose` runs
    /// when the sheet was left without either.
    func unfinishedLocksWarningSheet(
        refusal: Binding<UnfinishedLocksRefusal?>,
        finishRegistration: ((AssetLockBuiltOutPoint) -> Void)? = nil,
        payAgain: @escaping () -> Void,
        onClose: @escaping () -> Void = {}
    ) -> some View {
        modifier(UnfinishedLocksWarningModifier(
            refusal: refusal, finishRegistration: finishRegistration, payAgain: payAgain, onClose: onClose))
    }
}

private struct UnfinishedLocksWarningModifier: ViewModifier {
    @Binding var refusal: UnfinishedLocksRefusal?
    let finishRegistration: ((AssetLockBuiltOutPoint) -> Void)?
    let payAgain: () -> Void
    let onClose: () -> Void
    /// What the user chose in the sheet, run after its dismissal.
    @State private var followUp: (() -> Void)?

    func body(content: Content) -> some View {
        content.sheet(
            isPresented: Binding(get: { refusal != nil }, set: { if !$0 { refusal = nil } }),
            onDismiss: {
                let chosen = followUp
                followUp = nil
                (chosen ?? onClose)()
            },
            content: {
                if let refusal {
                    UnfinishedLocksWarningSheet(
                        viewModel: UnfinishedLocksWarningViewModel(refusal: refusal, actions: actions),
                        onClose: { self.refusal = nil })
                }
            })
    }

    private var actions: UnfinishedLocksWarningViewModel.Actions {
        .init(
            finishRegistration: finishRegistration.map { finish in
                { outPoint in leave(then: { finish(outPoint) }) }
            },
            payAgain: { leave(then: payAgain) })
    }

    private func leave(then action: @escaping () -> Void) {
        // Swiped away meanwhile: no dismissal is left to run the choice after.
        guard refusal != nil else { return }
        followUp = action
        refusal = nil
    }
}

#if DEBUG

private final class PreviewLocks: UnfinishedLocksSource {
    let locks: [UnfinishedAssetLock]
    init(_ locks: [UnfinishedAssetLock]) { self.locks = locks }
    func unfinishedAssetLocks() async throws -> [UnfinishedAssetLock] { locks }
    func acknowledgeUnfinishedAssetLock(outPoint: AssetLockBuiltOutPoint) async throws {
        throw UnfinishedLocksAcknowledgement.EarlierPaymentUsed()
    }
}

@MainActor
private func previewSheet(
    _ payment: UnfinishedLocksRefusal.Payment, count: UInt8 = 1, listed: Bool = true,
    // top-up not announced: a case of UnfinishedAssetLock.Action, not a payment.
    action: UnfinishedAssetLock.Action = .topUpIdentity(identityId: Data(repeating: 7, count: 32))
) -> some View {
    let outPoints = (0..<count).map { AssetLockBuiltOutPoint(rawBytes: Data(repeating: 0xA0 + $0, count: 32) + Data(count: 4))! }
    let locks = outPoints.map {
        UnfinishedAssetLock(
            outPoint: $0, fundingType: .identityTopUp, status: .instantSendLocked, amountDuffs: 1_000_000, action: action)
    }
    let source = PreviewLocks(listed ? locks : [])
    return Color.dash.primaryBackground.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            UnfinishedLocksWarningSheet(
                viewModel: UnfinishedLocksWarningViewModel(
                    refusal: .init(payment: payment, walletId: Data(count: 32), outPoints: outPoints),
                    actions: .init(payAgain: {}), source: { source }, isRunning: { _ in false }),
                onClose: {})
        }
}

#Preview("One top-up") { previewSheet(.topUp(identityId: Data(repeating: 7, count: 32))) }

#Preview("Three top-ups") { previewSheet(.topUp(identityId: Data(repeating: 7, count: 32)), count: 3) }

#Preview("May have gone through") { previewSheet(.topUp(identityId: Data(repeating: 7, count: 32)), listed: false) }

#Preview("Registration, no Finish") {
    previewSheet(.registration, action: .registrationSlotTaken(identityIndex: 0))
}

#Preview("Large Dynamic Type") {
    previewSheet(.topUp(identityId: Data(repeating: 7, count: 32)))
        .dynamicTypeSize(.accessibility3)
}

#endif
