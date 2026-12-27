//
//  Created by Roman Chornyi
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
import SwiftUI

extension View {
    /// Announces an internal transfer's progress on whichever surface the
    /// user is looking at.
    ///
    /// The confirm sheet no longer waits for the transfer — it hands off and
    /// closes — so nothing owned by the transfer is on screen when the outcome
    /// arrives. This is where it surfaces instead.
    func internalTransferToast(runner: InternalTransferRunner) -> some View {
        modifier(InternalTransferToastModifier(runner: runner))
    }
}

private struct InternalTransferToastModifier: ViewModifier {
    @ObservedObject var runner: InternalTransferRunner

    /// How long a progress or success notice stays up. A failure has no
    /// timer: its reason is the one thing the history will not show, so it
    /// stays until the user closes it.
    private static let duration: TimeInterval = 3
    /// Longer: it tells the user not to send again, which must not be missed.
    private static let submittedDuration: TimeInterval = 8

    /// Notices that tell the user not to send again stay up longer.
    private static func isLongNotice(_ notice: InternalTransferRunner.Notice) -> Bool {
        switch notice {
        case .submitted, .identityShielded(.stillConfirming):
            return true
        case .started, .busy, .succeeded, .drainPending, .failed, .needsCoinConsolidation,
             .identityShielded(.done), .identityShielded(.failed), .identityShielded(.busy):
            return false
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let notice = runner.notice, notice.coinConsolidationCheck == nil {
                    DashUIKit.Toast(
                        style: style(for: notice),
                        message: message(for: notice),
                        onDismiss: notice.isFailure ? { dismiss(notice) } : nil)
                        // The pinned DashUIKit draws the close glyph unlabelled,
                        // and for a failure it is the only way out — VoiceOver
                        // gets it as a named action on the toast. Only there:
                        // other notices cannot be closed, so they offer no action.
                        .accessibilityActions {
                            if notice.isFailure {
                                Button(String(localized: "Close",
                                    comment: "Payments › Internal transfer: VoiceOver action that closes the error notice at the bottom of the screen.")) { dismiss(notice) }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // The input-limit outcome is the shared sheet, not a toast: it
            // offers to combine the coins, which the user retries after.
            .coreCoinConsolidationSheet(check: Binding(
                get: { runner.notice?.coinConsolidationCheck },
                set: { if $0 == nil, runner.notice?.coinConsolidationCheck != nil { runner.notice = nil } }))
            .animation(.easeInOut(duration: 0.3), value: runner.notice)
            .task(id: runner.notice) {
                let isLong = runner.notice.map(Self.isLongNotice) == true
                guard let remaining = runner.notice?.remainingDisplayTime(
                    raisedAt: runner.noticeRaisedAt,
                    now: Date(),
                    duration: isLong ? Self.submittedDuration : Self.duration)
                else { return }

                guard remaining > 0 else {
                    runner.notice = nil
                    return
                }
                try? await Task.sleep(for: .seconds(remaining))
                // Cancelled when the notice changes or the view goes away, so
                // a later one restarts the countdown instead of being cut
                // short by the previous one.
                guard !Task.isCancelled else { return }
                runner.notice = nil
            }
    }

    /// Closes the notice this toast was drawn for, not whatever has replaced
    /// it since — a newer outcome must not be swept away by a stale tap.
    private func dismiss(_ notice: InternalTransferRunner.Notice) {
        if InternalTransferRunner.dismissal(of: notice, clears: runner.notice) {
            runner.notice = nil
        }
    }

    private func style(for notice: InternalTransferRunner.Notice) -> ToastStyle {
        switch notice {
        case .started: return .loading
        case .busy, .drainPending, .submitted: return .warning
        case .succeeded: return .success
        case .failed, .needsCoinConsolidation: return .error
        case .identityShielded(let outcome):
            switch outcome {
            case .done: return .success
            case .failed: return .error
            case .stillConfirming, .busy: return .warning
            }
        }
    }

    private func message(for notice: InternalTransferRunner.Notice) -> String {
        switch notice {
        case .started:
            return String(
                localized: "Transfer started",
                comment: "Internal transfer handed to the background runner")
        case .busy:
            return String(
                localized: "Another transfer is still in progress",
                comment: "A second internal transfer was started before the first finished")
        case .succeeded:
            return String(
                localized: "Transfer complete",
                comment: "Payments › Internal transfer: notice at the bottom of the screen when a transfer between the user's own balances finished.")
        case .submitted:
            return String(
                localized: "Transfer result unconfirmed. Don't resend it; wait for the wallet to sync and check its status.",
                comment: "The transfer may have reached the network; avoid sending twice")
        case .drainPending:
            return String(
                localized: "Max transfer status is pending. Open the pending transaction in History, or tap Max again, to check or resume it.",
                comment: "A wallet drain has an unresolved outcome")
        case .failed(let reason):
            return reason
        case .needsCoinConsolidation:
            return AssetLockInputLimit.message
        case .identityShielded(let outcome):
            return outcome.message
        }
    }
}
