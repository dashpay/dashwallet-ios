//
//  VoteResultSheet.swift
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
import SwiftUI

// MARK: - VoteResultSheet

/// A vote that landed on some masternodes and not on others (SCR-10): what
/// landed and what did not, per masternode, never rounded up to "done" or
/// down to "failed". Try again resends the failed ones only (AC-06b), and
/// is not offered when every failed one has no vote left (AC-15).
struct VoteResultSheet: View {
    let report: VoteCastReport
    let username: String
    let isRetrying: Bool
    let onTryAgain: () -> Void
    let onClose: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false), showsCloseButton: false) {
            VStack(alignment: .leading, spacing: 20) {
                DashUIKit.TopIntroView(
                    title: String(localized: "Vote partly cast",
                        comment: "Username voting: title of the sheet when a vote went through for some of the user's masternodes but not all."),
                    mainDescription: Self.summary(of: report, username: username),
                    descriptionColor: Color.dash.secondaryText)

                // Many ticked masternodes or long reasons scroll here, so
                // Close and Try again stay on screen below the report.
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(report.outcomes) { outcome in
                            row(outcome)
                        }
                    }
                    .modifier(DashUIKit.MenuViewModifier(shadowRadius: 20))
                    .padding(.vertical, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 360)

                HStack(spacing: 10) {
                    DashUIKit.DashButton(
                        text: String(localized: "Close", comment: "DashPay › Voting › result sheet when a vote was only partly cast: button that closes the sheet."),
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onClose)
                    // Not while every failed masternode has no vote left: a retry cannot land.
                    if report.offersTryAgain {
                        DashUIKit.DashButton(
                            text: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                            isLoading: isRetrying,
                            fillsWidth: true,
                            size: .large,
                            style: .filledBlue,
                            action: onTryAgain)
                    }
                }
            }
            .padding(20)
        }
    }

    private func row(_ outcome: VoteOutcome) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(outcome.node.serviceAddress ?? outcome.node.displayName)
                .dashFont(.subheadMedium)
                .foregroundStyle(Color.dash.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(Self.status(of: outcome, isRetrying: isRetrying))
                .dashFont(.footnote)
                .foregroundStyle(Self.color(of: outcome))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    /// "1 of 2 masternodes voted to approve johndoe. The other vote was not cast."
    /// A vote that may have landed is not counted as not cast; its row says so.
    static func summary(of report: VoteCastReport, username: String) -> String {
        let landed = report.succeeded.count, total = report.outcomes.count
        let format: String
        switch report.choice {
        case .towards:
            format = String(localized: "%1$d of %2$d masternodes voted to approve %3$@.",
                comment: "Username voting › Vote partly cast: summary. %1$d = votes that went through, %2$d = all masternodes the vote was sent from, %3$@ = the username.")
        case .lock:
            format = String(localized: "%1$d of %2$d masternodes voted to block %3$@.",
                comment: "Vote partly cast: summary. Block = vote against the name. %1$d = votes cast, %2$d = all masternodes the vote was sent from, %3$@ = the username.")
        case .abstain:
            format = String(localized: "%1$d of %2$d masternodes cancelled their vote on %3$@.",
                comment: "Username voting › Vote partly cast: summary of taking a vote back. %1$d = masternodes it worked for, %2$d = masternodes in total, %3$@ = the username.")
        }
        let landedSentence = String(format: format, landed, total, username)
        let notCastCount = report.failed.filter { !$0.mayHaveLanded }.count
        guard notCastCount > 0 else { return landedSentence }
        let notCast = notCastCount == 1
            ? String(localized: "The other vote was not cast.", comment: "Username voting › Vote partly cast: sentence after the summary when one vote failed.")
            : String(localized: "The other \(notCastCount) votes were not cast.",
                comment: "Username voting › Vote partly cast: sentence after the summary. %lld = the number of votes that failed (2 or more).")
        return landedSentence + " " + notCast
    }

    /// "✓ Voted", "Not cast — <reason>", "Result not confirmed" for a vote
    /// that may have landed, or "Sending…" while Try again runs.
    static func status(of outcome: VoteOutcome, isRetrying: Bool) -> String {
        if outcome.succeeded { return String(localized: "✓ Voted", comment: "Username voting › vote result: status of a masternode whose vote went through. Keep the check mark.") }
        if isRetrying { return String(localized: "Sending…", comment: "Username voting › vote result: status of a masternode's vote while it is being sent again.") }
        if outcome.mayHaveLanded { return outcome.failure ?? "" }
        return String(localized: "Not cast — \(outcome.failure ?? "")",
            comment: "Voting › vote result sheet: status of one masternode's vote that was not sent. Cast: submit a vote. %@ = the reason, an error message.")
    }

    /// Green for a vote that landed, neutral for one that may have, red otherwise.
    static func color(of outcome: VoteOutcome) -> Color {
        if outcome.succeeded { return Color.dash.green }
        return outcome.mayHaveLanded ? Color.dash.secondaryText : Color.dash.red
    }
}

// MARK: - QuickVotingResultSheet

/// A Quick voting run where some names' votes failed (SCR-10, Quick voting):
/// the names whose votes did not land, each with why. Try again resends the
/// failed votes only (AC-06b), and is not offered when every failed vote has
/// no vote left (AC-15).
struct QuickVotingResultSheet: View {
    let run: QuickVoteRunReport
    let username: (_ normalizedLabel: String) -> String
    let isRetrying: Bool
    let onTryAgain: () -> Void
    let onClose: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false), showsCloseButton: false) {
            VStack(alignment: .leading, spacing: 20) {
                DashUIKit.TopIntroView(
                    title: String(localized: "Quick voting partly done", comment: "Username voting: title of the sheet when Quick voting cast only some of its votes."),
                    mainDescription: Self.description(of: run),
                    descriptionColor: Color.dash.secondaryText)

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(run.reports.filter { !$0.failed.isEmpty }, id: \.normalizedLabel) { report in
                            row(report)
                        }
                    }
                    .modifier(DashUIKit.MenuViewModifier(shadowRadius: 20))
                    .padding(.vertical, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 360)

                HStack(spacing: 10) {
                    DashUIKit.DashButton(
                        text: String(localized: "Close", comment: "DashPay › Voting › Quick voting result sheet when some votes failed: button that closes the sheet."),
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onClose)
                    // Not while every failed vote has no vote left: a retry cannot land.
                    if run.offersTryAgain {
                        DashUIKit.DashButton(
                            text: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                            isLoading: isRetrying,
                            fillsWidth: true,
                            size: .large,
                            style: .filledBlue,
                            action: onTryAgain)
                    }
                }
            }
            .padding(20)
        }
    }

    /// The name, and the reason its first failed vote gives.
    private func row(_ report: VoteCastReport) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(username(report.normalizedLabel))
                .dashFont(.subheadMedium)
                .foregroundStyle(Color.dash.primaryText)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(Self.status(of: report, isRetrying: isRetrying))
                .dashFont(.footnote)
                .foregroundStyle(report.failed.first.map(VoteResultSheet.color(of:)) ?? Color.dash.red)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    /// Not "were not voted for" while some vote may have landed.
    static func description(of run: QuickVoteRunReport) -> String {
        run.reports.contains { $0.failed.contains(where: \.mayHaveLanded) }
            ? String(localized: "Some votes were not cast or their result is not confirmed:",
                comment: "Username voting › Quick voting partly done: text above the list of usernames whose votes failed or are unconfirmed.")
            : String(localized: "Some votes were not cast. These usernames were not voted for:",
                comment: "Username voting › Quick voting partly done: text above the list of usernames whose votes failed.")
    }

    /// The status of a name's first failed vote, as on the single vote's sheet.
    static func status(of report: VoteCastReport, isRetrying: Bool) -> String {
        report.failed.first.map { VoteResultSheet.status(of: $0, isRetrying: isRetrying) } ?? ""
    }
}

// MARK: - Previews

#if DEBUG
private func resultPreviewNode(_ byte: UInt8) -> VoterNode {
    VoterNode(proTxHash: Data([byte]), isEvonode: false, typeIndex: UInt32(byte),
              serviceAddress: "172.16.\(byte).10:9999", keySource: .walletIndex(UInt32(byte)))
}

private let resultPreviewReport = VoteCastReport(
    normalizedLabel: "johndoe",
    choice: .towards(identityId: "contender"),
    outcomes: [
        VoteOutcome(node: resultPreviewNode(1), failure: nil),
        VoteOutcome(node: resultPreviewNode(2), failure: "The network did not answer. Try again in a moment."),
    ])

#Preview("One of two") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(report: resultPreviewReport, username: "johndoe", isRetrying: false,
                        onTryAgain: {}, onClose: {})
    }
}

private let quickRunPreview = QuickVoteRunReport(reports: [
    VoteCastReport(normalizedLabel: "alice", choice: .towards(identityId: "a"),
                   outcomes: [VoteOutcome(node: resultPreviewNode(1), failure: nil)]),
    VoteCastReport(normalizedLabel: "johndoe", choice: .towards(identityId: "j"),
                   outcomes: [VoteOutcome(node: resultPreviewNode(1), failure: "The network did not answer.")]),
    VoteCastReport(normalizedLabel: "averyveryverylongusernamethatkeepsgoing", choice: .towards(identityId: "v"),
                   outcomes: [VoteOutcome.noVotesLeft(resultPreviewNode(2))]),
])

#Preview("Quick voting, two names failed") {
    Color.clear.sheet(isPresented: .constant(true)) {
        QuickVotingResultSheet(run: quickRunPreview, username: { $0 }, isRetrying: false,
                               onTryAgain: {}, onClose: {})
    }
}

#Preview("Quick voting, every failure out of votes") {
    Color.clear.sheet(isPresented: .constant(true)) {
        QuickVotingResultSheet(
            run: QuickVoteRunReport(reports: [
                VoteCastReport(normalizedLabel: "alice", choice: .towards(identityId: "a"),
                               outcomes: [VoteOutcome(node: resultPreviewNode(1), failure: nil)]),
                VoteCastReport(normalizedLabel: "johndoe", choice: .towards(identityId: "j"),
                               outcomes: [VoteOutcome.noVotesLeft(resultPreviewNode(2))]),
            ]),
            username: { $0 }, isRetrying: false, onTryAgain: {}, onClose: {})
    }
}

#Preview("Quick voting, one result not confirmed") {
    Color.clear.sheet(isPresented: .constant(true)) {
        QuickVotingResultSheet(
            run: QuickVoteRunReport(reports: [
                VoteCastReport(normalizedLabel: "alice", choice: .towards(identityId: "a"),
                               outcomes: [VoteOutcome.unconfirmed(resultPreviewNode(1))]),
                VoteCastReport(normalizedLabel: "johndoe", choice: .towards(identityId: "j"),
                               outcomes: [VoteOutcome(node: resultPreviewNode(1), failure: "No answer.")]),
            ]),
            username: { $0 }, isRetrying: false, onTryAgain: {}, onClose: {})
    }
}

#Preview("Quick voting, retrying") {
    Color.clear.sheet(isPresented: .constant(true)) {
        QuickVotingResultSheet(run: quickRunPreview, username: { $0 }, isRetrying: true,
                               onTryAgain: {}, onClose: {})
    }
}

#Preview("Cancel, one masternode out of votes") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(
            report: VoteCastReport(
                normalizedLabel: "johndoe",
                choice: .abstain,
                outcomes: [
                    VoteOutcome(node: resultPreviewNode(1), failure: nil),
                    VoteOutcome.noVotesLeft(resultPreviewNode(2)),
                ]),
            username: "johndoe", isRetrying: false,
            onTryAgain: {}, onClose: {})
    }
}

#Preview("One result not confirmed") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(
            report: VoteCastReport(
                normalizedLabel: "johndoe",
                choice: .towards(identityId: "contender"),
                outcomes: [
                    VoteOutcome(node: resultPreviewNode(1), failure: nil),
                    VoteOutcome.unconfirmed(resultPreviewNode(2)),
                    VoteOutcome(node: resultPreviewNode(3), failure: "The network did not answer."),
                ]),
            username: "johndoe", isRetrying: false,
            onTryAgain: {}, onClose: {})
    }
}

#Preview("Retrying") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(report: resultPreviewReport, username: "johndoe", isRetrying: true,
                        onTryAgain: {}, onClose: {})
    }
}

#Preview("Block, three failed, long reason") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(
            report: VoteCastReport(
                normalizedLabel: "somelongusernamethatkeepsgoing",
                choice: .lock,
                outcomes: [VoteOutcome(node: resultPreviewNode(1), failure: nil)]
                    + (2...4).map {
                        VoteOutcome(
                            node: resultPreviewNode(UInt8($0)),
                            failure: "This masternode has already voted on this username 5 times.")
                    }),
            username: "somelongusernamethatkeepsgoing", isRetrying: false,
            onTryAgain: {}, onClose: {})
    }
}
#Preview("Twelve masternodes, long reasons") {
    Color.clear.sheet(isPresented: .constant(true)) {
        VoteResultSheet(
            report: VoteCastReport(
                normalizedLabel: "johndoe",
                choice: .towards(identityId: "contender"),
                outcomes: (1...12).map {
                    VoteOutcome(
                        node: resultPreviewNode(UInt8($0)),
                        failure: $0.isMultiple(of: 3)
                            ? nil : "The network did not answer in time. Check your connection and try again.")
                }),
            username: "johndoe", isRetrying: false,
            onTryAgain: {}, onClose: {})
    }
}
#endif
