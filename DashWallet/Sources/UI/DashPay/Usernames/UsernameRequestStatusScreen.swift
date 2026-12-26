//
//  UsernameRequestStatusScreen.swift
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

// MARK: - UsernameRequestStatusViewModel

/// Live status of *this wallet's* pending contested username submission.
///
/// The counterpart to `VotingViewModel`, which is about voting on other
/// people's names. This one answers "how is my own request doing", reading the
/// same contest from Platform and highlighting our own contender.
@MainActor
final class UsernameRequestStatusViewModel: ObservableObject {
    @Published private(set) var voteState: DPNSContestVoteState?
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    /// `false` until the first fetch settles, so "not indexed yet" is not
    /// shown while the first query is still in flight.
    @Published private(set) var hasLoadedOnce = false

    /// The proof-of-identity link published for this request, when there is
    /// one. Read from the `identityVerify` document rather than a local note —
    /// what voters can see is the only thing worth reporting here.
    @Published private(set) var verificationURL: URL?
    @Published private(set) var isPublishingVerification = false
    /// The published-link lookup is in flight. Starts `true`: the screen's
    /// `.task` always runs that read, and until it answers `verificationURL`
    /// is nil for two different reasons — nothing published, or not read yet.
    /// Treating those as one offered "Verify Now" over a link that was about
    /// to appear, inviting a second publication of a link the user already has.
    @Published private(set) var isReadingVerification = true
    /// The last lookup failed, so `verificationURL == nil` means "unknown",
    /// not "nothing published". Kept apart for the same reason as the reading
    /// state: offering "Verify Now" here invites publishing a second link over
    /// one that may already be on Platform — which the contract then refuses.
    @Published private(set) var didVerificationLookupFail = false
    /// Non-nil drives the failure alert. Cancelling the PIN is not an error.
    @Published var verificationError: String?

    /// The submitted label, as recorded at submission time.
    let label: String

    /// The instant username that failed next to this request, while the
    /// identity still has no name of its own to use during the vote.
    /// Published and re-read on appear and on registration-status
    /// notifications: the coordinator writes the record after the form has
    /// already handed off, and a retry can register the name while this
    /// screen is up.
    @Published private(set) var failedCompanion: UsernamePrefs.FailedCompanion?

    /// `rebuildSnapshot` rebuilds the identity snapshot (on appear, where a
    /// retry may just have registered the name); notifications read the cached
    /// one, so a burst of them does not rebuild it each time.
    func refreshFailedCompanion(rebuildSnapshot: Bool = false) {
        // No record is the usual case: answered without touching the identity.
        guard let failed = UsernamePrefs.shared.failedCompanion,
              DWContestedNameStatusService.labelsMatch(failed.contestedLabel, label) else {
            failedCompanion = nil
            return
        }
        // Any registration still running — the retry of that name, or the
        // request itself finishing its later steps — would refuse a Try again,
        // and may yet change the answer: nothing is offered until it settles.
        if DWIdentityRegistrationCoordinator.shared.isAttemptActive {
            failedCompanion = nil
            return
        }
        let snapshot = rebuildSnapshot
            ? DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
            : DWCurrentUserIdentityInfo.shared.snapshotForReading
        // Names still loading: an empty list proves nothing about the
        // instant name, so nothing is claimed either way.
        guard !snapshot.isLoading, snapshot.namesAreLoaded else {
            failedCompanion = nil
            return
        }
        // A record outliving its request has nothing left to report on. The
        // bookmark answers nothing while the identity is unresolved, so the
        // identity's own pending name counts too — the same fallback the hosts
        // open this screen through.
        let isPending = DWContestedNameStatusService.shared.isPendingLabel(label)
            || snapshot.pendingContestedName.map { DWContestedNameStatusService.labelsMatch($0, label) } == true
        guard isPending else {
            failedCompanion = nil
            return
        }
        if snapshot.usernames.contains(where: { DWContestedNameStatusService.labelsMatch($0, failed.username) }) {
            // The retry registered it: nothing is missing any more.
            UsernamePrefs.shared.clearFailedCompanion(forUsername: failed.username)
            failedCompanion = nil
            return
        }
        failedCompanion = snapshot.username == nil ? failed : nil
    }
    private let contestsService: ContestedNamesService
    private let identityVerify = IdentityVerifyService.shared

    init(label: String, contestsService: ContestedNamesService? = nil) {
        self.label = label
        self.contestsService = contestsService ?? ContestedNamesService()
    }

    /// Platform's authoritative deadline once the contest is indexed; until
    /// then the conservative submission-time estimate. `nil` when neither is
    /// known — rendered as "Not available yet" rather than a guess.
    var votingEndTime: Date? {
        // This screen's own label, not `pendingVotingEndTime` — that one
        // answers for the OLDEST bookmark, so a second request opened while an
        // earlier one was still running showed the earlier one's date.
        guard let network = WalletEnvironment.network else { return nil }
        return DWContestedNameStatusService.shared.pendingVotingEndTime(label: label, for: network)
    }

    /// Whether this network can carry a verification link at all
    /// (`identity-verify` is deployed on mainnet and testnet only).
    var canVerifyIdentity: Bool {
        identityVerify.isAvailable
    }

    /// Reads the published link, if any. Quiet on failure — no alert: the
    /// link is extra information about a request whose status is already on
    /// screen, so a lookup that fails must not present itself as the request
    /// failing. The link row reports it in place, with a retry.
    func refreshVerificationURL() async {
        guard identityVerify.isAvailable else {
            isReadingVerification = false
            return
        }
        isReadingVerification = true
        defer { isReadingVerification = false }
        do {
            verificationURL = try await identityVerify.publishedURL(forLabel: label)
            didVerificationLookupFail = false
        } catch {
            verificationURL = nil
            didVerificationLookupFail = true
        }
    }

    /// Publishes `url` as this request's proof of identity (PIN-gated inside
    /// the service). On success the link is what the screen shows from then
    /// on, in place of the invitation to add one.
    func publishVerification(url: URL) async {
        guard !isPublishingVerification else { return }
        isPublishingVerification = true
        defer { isPublishingVerification = false }

        do {
            verificationURL = try await identityVerify.publish(url: url, forLabel: label)
            didVerificationLookupFail = false
        } catch IdentityVerifyService.ServiceError.authCancelled {
            // The user backed out of the PIN prompt; nothing happened.
        } catch {
            verificationError = (error as? LocalizedError)?.errorDescription
                ?? String(describing: error)
        }
    }

    /// Our own identity in the base58 form contenders are reported in — and
    /// the form the details screen prints it in.
    var identityIdBase58: String? {
        DWCurrentUserIdentityInfo.shared.identityId.map { ScriptAddressCodec.base58Encode($0) }
    }

    private var myIdentityId: String? { identityIdBase58 }

    func isMe(_ contender: DPNSContender) -> Bool {
        guard let myIdentityId else { return false }
        return contender.identityId == myIdentityId
    }

    /// Our contender row, when Platform has indexed our submission.
    var myContender: DPNSContender? {
        voteState?.contenders.first { isMe($0) }
    }

    var leadingContender: DPNSContender? {
        voteState?.contenders.max { $0.voteTally < $1.voteTally }
    }

    /// `true` when a lock vote currently outranks every contender — the name
    /// would go to nobody rather than to the leader.
    var lockIsLeading: Bool {
        guard let voteState else { return false }
        return voteState.lockVotes > (leadingContender?.voteTally ?? 0)
    }

    func refresh() async {
        isLoading = true
        defer {
            isLoading = false
            hasLoadedOnce = true
        }

        do {
            let normalized = try contestsService.requireNormalizedLabel(for: label)
            voteState = try await contestsService.voteState(normalizedLabel: normalized)
            loadError = nil
        } catch {
            loadError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        }
    }

    #if DASHPAY
    // MARK: Temporary username (DASHPAY only — the field model and the
    // marketplace registration live in dashpay-target-only files)

    #endif
}

// MARK: - UsernameRequestStatusScreen

/// "Your username request" — reached from the More menu's DashPay row while a
/// contested submission is still being voted on.
struct UsernameRequestStatusScreen: View {
    @StateObject var viewModel: UsernameRequestStatusViewModel
    /// Pops this screen. Both hosts push it into a stack that hides the UIKit
    /// bar (`BaseNavigationController` leaves it hidden for a plain
    /// `UIHostingController`), so the way back is this screen's own bar —
    /// the same `DashUIKit.NavigationBar` the create-username form uses.
    var onBack: () -> Void = {}
    /// "What is username voting?" — the explainer, one level behind this
    /// screen, exactly as Android places it (`ivInfo` on the request-details
    /// screen, not on the row that leads here).
    @State private var showVotingInfo = false
    /// The proof-of-identity screen: copy the post text, paste the link back.
    @State private var showVerifyIdentity = false
    /// Registers a failed instant username again: the host opens the create
    /// form prefilled with it. nil hides the retry.
    var onRetryCompanion: ((String) -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Two controls only, as on Android's toolbar: the way back and the
            // explainer. The screen's own title lives in the intro below it,
            // where it can carry a sentence with it.
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button(action: onBack) },
                trailing: {
                    Button {
                        showVotingInfo = true
                    } label: {
                        DashUIKit.InfoRoundIcon(size: 20, color: .dash.blue)
                            .frame(width: 30, height: 30)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(String(localized: "What is username voting?",
                        comment: "DashPay row and Request details info button, and its sheet title. Username voting = masternode owners vote on who gets a name."))
                })

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    DashUIKit.TopIntroView(
                        title: String(localized: "Request details",
                            comment: "Request details: screen title, details of a username request (the user's own, or one voted on). Request = asking for a name."),
                        mainDescription: votingPeriodStatus)
                        .padding(.horizontal, 20)

                    detailsCard

                    if let failed = viewModel.failedCompanion {
                        failedCompanionSection(failed)
                    }

                    if let loadError = viewModel.loadError {
                        VotingBanner(text: loadError, tone: .error)
                            .padding(.horizontal, 20)
                    }

                    // Four rows and nothing else, as on Android's request
                    // details. The contenders list, the masternode tallies and
                    // the companion-name offer used to sit here; the offer is
                    // part of the submission flow (the instant-username sheet)
                    // and the tallies answer a question this screen does not
                    // ask.
                    if !viewModel.hasLoadedOnce, viewModel.loadError == nil {
                        caption(String(localized: "Checking the contest…",
                            comment: "Username request details: caption while the app reads the username vote. Contest = a vote between people asking for the same name."))
                    }
                }
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            .refreshable {
                await viewModel.refresh()
                await viewModel.refreshVerificationURL()
            }
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .sheet(isPresented: $showVotingInfo) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                fallback: 600
            ) {
                VotingInfoScreen(
                    action: { showVotingInfo = false },
                    buttonLabel: String(localized: "Close",
                        comment: "DashPay › Username request status › Voting info sheet: button that closes the explainer about username voting."))
            }
        }
        .task {
            viewModel.refreshFailedCompanion(rebuildSnapshot: true)
            await viewModel.refresh()
            await viewModel.refreshVerificationURL()
        }
        .onReceive(NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated)) { _ in
            viewModel.refreshFailedCompanion()
        }

        .sheet(isPresented: $showVerifyIdentity) {
            // The library's sheet, not a `NavigationView` with a Cancel item:
            // its close control is the way out, and the screen carries its own
            // heading — a navigation title on top of it was the same words
            // twice.
            // Full height, not self-sizing: the screen has a text field, and a
            // self-sizing sheet lays its content out at a fixed ideal height, so
            // nothing can scroll out from under the keyboard.
            DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                VerifyIdentityScreen(
                    username: viewModel.label,
                    onConfirmed: { url in
                        showVerifyIdentity = false
                        guard let url else { return }
                        Task { await viewModel.publishVerification(url: url) }
                    })
            }
        }
        .alert(
            String(localized: "Could not publish the link", comment: "Username request details: alert title when publishing the user's proof link to Dash Platform failed."),
            isPresented: Binding(
                get: { viewModel.verificationError != nil },
                set: { if !$0 { viewModel.verificationError = nil } })
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) { viewModel.verificationError = nil }
        } message: {
            Text(viewModel.verificationError ?? "")
        }
    }

    /// The instant username asked for with this request did not register, so
    /// the user has no name to use while the vote runs. Says so, with the
    /// reason, and offers to register it again on its own.
    private func failedCompanionSection(_ failed: UsernamePrefs.FailedCompanion) -> some View {
        // `caption` carries its own 20 pt inset, so the other two take theirs
        // individually rather than from the stack.
        VStack(alignment: .leading, spacing: 12) {
            VotingBanner(
                text: String(localized: "The instant username “\(failed.username)” could not be registered, so you have no username to use while the vote runs.",
                    comment: "Username request details: error banner. Instant username = a second, uncontested name requested to use during the vote. %@ = that instant username."),
                tone: .error)
                .padding(.horizontal, 20)
            // Only a recognised cause is worth a line; an unrecognised one
            // comes back unchanged as Platform's debug text.
            let worded = UsernameRegistrationFailureWording.message(forRaw: failed.reason, username: failed.username)
            if !failed.reason.isEmpty, worded != failed.reason {
                caption(worded)
            }
            if let onRetryCompanion {
                DashUIKit.DashButton(
                    text: String(localized: "Try again", comment: "Button, a verb: repeat the action that just failed. Shown under an error on many screens."),
                    fillsWidth: true,
                    size: .medium,
                    style: .tintedBlue,
                    action: { onRetryCompanion(failed.username) })
                    .padding(.horizontal, 20)
            }
        }
    }

    /// Describes only what Platform actually reported. A contest that is not
    /// indexed yet says so instead of implying voting is under way.
    /// Row metrics copied from `OrderPreviewView`, so a detail row here reads
    /// as the same component the swap flow shows.
    private enum Layout {
        static let cardSpacing: CGFloat = 2
        static let rowHPadding: CGFloat = 14
        static let rowVPadding: CGFloat = 12
        static let labelSpacing: CGFloat = 20
        static let rowMinHeight: CGFloat = 46
    }

    /// The four rows Android's request-details screen carries: the name, the
    /// proof link, the identity it was requested by, and when the result is
    /// due.
    private var detailsCard: some View {
        card {
            detailRow(String(localized: "Username", comment: "Label of a row or field with a DashPay username, the user's name on Dash Platform. A noun.")) {
                Text(viewModel.label)
            }

            detailRow(String(localized: "Link", comment: "Request details: row title, a noun: the web link the requester published to prove the username is theirs.")) {
                linkValue
            }

            detailRow(String(localized: "Identity",
                comment: "DashPay › Username request status: row title above the identity ID that requested the username. Identity = an account on Dash Platform.")) {
                Text(identityText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            detailRow(String(localized: "Results", comment: "Usernames › Request status: row title, a noun: the result of the vote on the requested username.")) {
                Text(resultsText)
            }
        }
    }

    /// Published link, the invitation to add one, or nothing to show — the
    /// three states Android puts in this slot (`linkLayout` / `verifyNowLayout`
    /// / `none`).
    @ViewBuilder
    private var linkValue: some View {
        if let url = viewModel.verificationURL {
            Link(destination: url) {
                HStack(spacing: 6) {
                    Text(url.absoluteString)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "arrow.up.right.square")
                }
                .foregroundStyle(Color.dash.blue)
            }
        } else if viewModel.isReadingVerification {
            // Reading, not "nothing there": the publish invitation would be
            // offering work the user may have already done.
            HStack(spacing: 6) {
                SwiftUI.ProgressView()
                Text(String(localized: "Checking…", comment: "Request details: status text next to a spinner while the app checks something (the proof link or the vote)."))
            }
            .foregroundStyle(Color.dash.secondaryText)
        } else if viewModel.didVerificationLookupFail {
            // Not "Verify Now": the lookup did not answer, so a link may well
            // be published already. Same wording as the contender details.
            Button {
                Task { await viewModel.refreshVerificationURL() }
            } label: {
                HStack(spacing: 6) {
                    Text(String(localized: "Could not check — retry",
                        comment: "Request details › Link row: button shown when checking for the proof link failed; tapping it checks again."))
                    Image(systemName: "arrow.clockwise")
                }
                .foregroundStyle(Color.dash.blue)
            }
        } else if viewModel.canVerifyIdentity {
            Button {
                showVerifyIdentity = true
            } label: {
                HStack(spacing: 6) {
                    if viewModel.isPublishingVerification {
                        // `SwiftUI.ProgressView` spelled out: the app has a
                        // UIKit `ProgressView` of its own, and the bare name
                        // resolves to it.
                        SwiftUI.ProgressView()
                    }
                    Text(String(localized: "Verify Now",
                        comment: "Username request details › Link row: button that opens the screen to publish a link proving the username is the user's."))
                }
                .foregroundStyle(Color.dash.blue)
            }
            .disabled(viewModel.isPublishingVerification)
        } else {
            Text(String(localized: "None",
                comment: "Usernames › Username request status: shown in the verification row when no verification link has been posted. A pronoun: no link."))
                .foregroundStyle(Color.dash.tertiaryText)
        }
    }

    /// The identity that owns the request, in the base58 form Platform reports
    /// contenders in. Truncated in the middle by the row, never shortened here
    /// — a partial id that looks complete is worse than an elided one.
    private var identityText: String {
        viewModel.identityIdBase58 ?? String(localized: "Not available yet",
            comment: "Username request details: row value when the identity or the vote end date is not known yet.")
    }

    /// When the result is due, or what it was once the vote is over. Android
    /// assumes a finished vote means the name went to someone else; we have the
    /// outcome from Platform, so the real one is reported instead.
    private var resultsText: String {
        if let voteState = viewModel.voteState, case .ongoing = voteState.outcome {
            return votingEndText
        }
        if viewModel.voteState != nil {
            return statusText
        }
        return votingEndText
    }

    private var votingEndText: String {
        guard let endTime = viewModel.votingEndTime else {
            return String(localized: "Not available yet", comment: "Username request details: row value when the identity or the vote end date is not known yet.")
        }
        return DWDateFormatter.sharedInstance.dateAndTime(from: endTime)
    }

    /// The sentence under the title, as Android words it — and its
    /// past-tense twin once voting is over.
    private var votingPeriodStatus: String {
        if let voteState = viewModel.voteState, case .ongoing = voteState.outcome {
            return String(localized: "After the voting ends we will notify you about its results",
                comment: "Username request details: text under the title while the username vote is still running.")
        }
        if viewModel.voteState != nil {
            return String(localized: "Voting has ended",
                comment: "Username voting: the vote on this username is over. Shown on the user's request details, and as the reason a vote was not cast.")
        }
        return String(localized: "After the voting ends we will notify you about its results",
            comment: "Username request details: text under the title while the username vote is still running.")
    }

    /// One labelled row, with the metrics of `OrderPreviewTableRow`. A
    /// `ViewBuilder` trailing rather than a string: two of the four rows are a
    /// link and a button.
    @ViewBuilder
    private func detailRow<Value: View>(
        _ label: String,
        @ViewBuilder value: () -> Value
    ) -> some View {
        HStack(alignment: .top, spacing: Layout.labelSpacing) {
            Text(label)
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.tertiaryText)
                .fixedSize()

            value()
                .dashFont(.subhead)
                .foregroundColor(Color.dash.primaryText)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Layout.rowHPadding)
        .padding(.vertical, Layout.rowVPadding)
        .frame(minHeight: Layout.rowMinHeight)
    }

    /// A card of rows, optionally captioned — the grouping `OrderPreviewView`
    /// uses for its table.
    @ViewBuilder
    private func card<Content: View>(
        _ caption: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let caption {
                Text(caption)
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .padding(.horizontal, 20)
            }

            VStack(spacing: Layout.cardSpacing) {
                content()
            }
            .modifier(MenuViewModifier(shadowRadius: 20))
            .padding(.horizontal, 20)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .dashFont(.footnote)
            .foregroundStyle(Color.dash.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 20)
    }

    private var statusText: String {
        guard let voteState = viewModel.voteState else {
            return viewModel.hasLoadedOnce
                ? String(localized: "Waiting for Dash Platform", comment: "Username request details › Results row: Dash Platform has not reported the vote on this username yet.")
                : String(localized: "Checking…", comment: "Request details: status text next to a spinner while the app checks something (the proof link or the vote).")
        }
        switch voteState.outcome {
        case .ongoing:
            if viewModel.lockIsLeading {
                return String(localized: "Voting in progress — lock votes are ahead",
                    comment: "Username request details › Results row: the vote is running and the votes to lock (block) the name lead. Lock = nobody gets the name.")
            }
            if let mine = viewModel.myContender, mine.id == viewModel.leadingContender?.id {
                return String(localized: "Voting in progress — you are ahead", comment: "Username request details › Results row: the vote is running and the user's request leads.")
            }
            return String(localized: "Voting in progress", comment: "User's username request: status that masternode owners are still voting on who gets the requested username.")
        case .wonBy(let identityId):
            return identityId == viewModel.myContender?.identityId
                ? String(localized: "You won this username", comment: "Username request details › Results row: the vote ended and the user got the requested username.")
                : String(localized: "This username went to someone else",
                    comment: "Username request details › Results row: the vote ended and another user got the requested username.")
        case .locked:
            return String(localized: "Locked — nobody receives this username",
                comment: "Username request details › Results row: the vote ended with the name locked (blocked), so nobody can have it.")
        case .noWinner:
            return String(localized: "Voting ended with no winner", comment: "Username request details › Results row: the vote ended without anyone getting the name.")
        }
    }

    private var statusColor: Color {
        guard let voteState = viewModel.voteState else { return Color.dash.secondaryText }
        switch voteState.outcome {
        case .ongoing: return Color.dash.secondaryText
        case .wonBy(let identityId):
            return identityId == viewModel.myContender?.identityId ? .green : .red
        case .locked, .noWinner: return .orange
        }
    }
}
