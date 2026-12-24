//
//  AppSignSheet.swift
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
import UIKit

/// A `dashpay://sign` request: what an app asks the wallet to sign, the
/// user's decision, and what came of it. Everything shown comes from the view
/// model.
struct AppSignSheet: View {
    @ObservedObject var viewModel: AppSignViewModel
    /// Presents the identity top-up; `nil` where this build has none.
    var onTopUp: (() -> Void)?

    var body: some View {
        if viewModel.phase == .returning {
            DashConnectReturnStep(
                host: viewModel.returnHost ?? "", note: viewModel.note,
                onOpen: viewModel.returnToApp, onStay: viewModel.close)
        } else if case .notInWallet(let request) = viewModel.phase {
            AppSignNotInWalletView(
                request: request, returnHost: viewModel.returnHost, note: viewModel.note,
                onReturn: viewModel.returnToApp, onClose: viewModel.close)
        } else {
            // No title in the bar: the content below names the request. A
            // swipe-down goes to the presenter, which declines without asking
            // about a return.
            DashUIKit.BottomSheet(
                showBackButton: .constant(false),
                isDismissalEnabled: .constant(!viewModel.isApproving),
                isCloseButtonEnabled: !viewModel.isApproving,
                onClose: close,
                background: Color.dash.secondaryBackground
            ) {
                content
                    .dashConnectErrorToast(noteOverContent, onDismiss: { viewModel.note = nil })
            }
        }
    }

    private func close() {
        if case .approval = viewModel.phase { viewModel.decline() } else { viewModel.close() }
    }

    /// The approval shows the note over its own buttons.
    private var noteOverContent: String? {
        if case .approval = viewModel.phase { return nil }
        return viewModel.note
    }

    @ViewBuilder private var content: some View {
        switch viewModel.phase {
        case .checking:
            AppSignProgress(text: String(localized: "Checking the request…", comment: "DashConnect sign"))
        case .sending:
            AppSignProgress(
                text: String(localized: "Waiting for Dash Platform…", comment: "DashConnect sign: a signed request is on its way"),
                detail: String(
                    localized: "This usually takes a few seconds, sometimes about a minute. You can close this. Open the request again to see the result.",
                    comment: "DashConnect sign: a signed request is on its way"))
        case .approval(let approval):
            AppSignApproval(viewModel: viewModel, approval: approval)
        case .otherIdentity(let id, let name, _):
            let shown = name ?? DashConnectIdentifierFormatting.truncateMiddle(id.toBase58String())
            AppSignOutcomeView(
                illustration: .none,
                title: String(localized: "This request is for \(shown)", comment: "DashConnect sign: the placeholder is the name of another identity of the wallet"),
                text: String(
                    localized: "Your wallet is using another identity. Switch to \(shown) to continue. Your wallet then uses it everywhere, until you switch back.",
                    comment: "DashConnect sign: the placeholder is the name of another identity of the wallet"),
                detail: id.toBase58String(), returnHost: viewModel.returnHost
            ) {
                primary(String(
                    localized: "Switch to \(shown)",
                    comment: "DashConnect sign: the placeholder is the name of another identity of the wallet"), viewModel.switchIdentity)
                leaveButtons
            }
        case .unreadable:
            AppSignOutcomeView(
                illustration: .error,
                title: String(localized: "Could not check this request", comment: "DashConnect sign"),
                text: AppSignViewModel.unreadableText, returnHost: nil
            ) {
                // No way back to the app: nothing has been answered yet.
                primary(String(localized: "Try again", comment: ""), { viewModel.check() })
                secondary(closeText, viewModel.close)
            }
        case .finished(let result):
            finished(result)
        case .notInWallet, .returning:
            EmptyView()
        }
    }

    private func finished(_ result: AppSignViewModel.Result) -> some View {
        AppSignOutcomeView(
            illustration: Self.illustration(of: result),
            title: Self.title(of: result), text: Self.text(of: result) + toppedUpText(result), detail: Self.detail(of: result),
            returnHost: viewModel.returnHost
        ) {
            if result == .insufficientCredits, let onTopUp {
                primary(String(localized: "Top up identity", comment: "DashConnect approve sheet"), onTopUp)
            }
            if AppSignViewModel.canSendAgain(result) {
                let text = result == .pending
                    ? String(localized: "Check again", comment: "DashConnect sign: ask Platform again what came of a sent request")
                    : String(localized: "Try again", comment: "")
                if result == .insufficientCredits, onTopUp != nil {
                    secondary(text, viewModel.sendAgain)
                } else {
                    primary(text, viewModel.sendAgain)
                }
            }
            if result == .insufficientCredits, onTopUp != nil, let host = viewModel.returnHost {
                // Three ways on; the close button stays in the wallet.
                button(returnText(host), style: .tintedBlue, viewModel.returnToApp)
            } else if AppSignViewModel.canSendAgain(result) {
                leaveButtons
            } else if let host = viewModel.returnHost {
                primary(returnText(host), viewModel.returnToApp)
                secondary(stayText, viewModel.close)
            } else {
                primary(String(localized: "Done", comment: ""), viewModel.close)
            }
        }
    }

    /// Under a button that goes on with the request: back to the app, or just
    /// closing.
    @ViewBuilder private var leaveButtons: some View {
        if let host = viewModel.returnHost {
            button(returnText(host), style: .tintedBlue, viewModel.returnToApp)
            secondary(stayText, viewModel.close)
        } else {
            secondary(closeText, viewModel.close)
        }
    }

    private func returnText(_ host: String) -> String {
        String(localized: "Return to \(host)", comment: "DashConnect sign: the placeholder is a website, e.g. yap.pr")
    }

    private var stayText: String {
        String(localized: "Stay in the wallet", comment: "DashConnect: do not return to an app the wallet does not know")
    }

    private var closeText: String { String(localized: "Close", comment: "") }

    private func primary(_ text: String, _ action: @escaping () -> Void) -> some View {
        button(text, style: .filledBlue, action)
    }

    private func secondary(_ text: String, _ action: @escaping () -> Void) -> some View {
        button(text, style: .tintedGray, action)
    }

    private func button(_ text: String, style: DashUIKit.DashButtonStyle, _ action: @escaping () -> Void) -> some View {
        DashUIKit.DashButton(text: text, fillsWidth: true, size: .large, style: style, action: action)
    }

    /// The credits stay when the request they were for does not go through.
    private func toppedUpText(_ result: AppSignViewModel.Result) -> String {
        guard viewModel.hasToppedUp, result.status != .ok, result.status != .pending else { return "" }
        return "\n\n" + String(
            localized: "The top-up went through, and its credits stay on your identity.",
            comment: "DashConnect sign: a request failed after the identity was topped up for it")
    }

    // MARK: - Results in words

    private static func illustration(of result: AppSignViewModel.Result) -> AppSignIllustration {
        switch result {
        case .confirmed, .alreadyDone: return .success
        case .pending: return .waiting
        case .notSent, .stale, .insufficientCredits, .rejected, .refused: return .error
        }
    }

    private static func title(of result: AppSignViewModel.Result) -> String {
        switch result {
        case .confirmed:
            return String(localized: "Done", comment: "DashConnect sign: the request is confirmed on Platform")
        case .alreadyDone:
            return String(localized: "Already done", comment: "DashConnect sign: the request was approved and confirmed before")
        case .pending:
            return String(localized: "Waiting for Dash Platform", comment: "DashConnect sign: sent, result unknown")
        case .notSent:
            return String(localized: "Not sent yet", comment: "DashConnect sign: signed, but never sent")
        case .stale:
            return String(localized: "This request is out of date", comment: "DashConnect sign")
        case .insufficientCredits:
            return String(localized: "Identity balance too low", comment: "DashConnect sign")
        case .rejected:
            return String(localized: "Dash Platform refused this request", comment: "DashConnect sign")
        case .refused:
            return String(localized: "This request cannot be signed", comment: "DashConnect sign")
        }
    }

    private static func text(of result: AppSignViewModel.Result) -> String {
        switch result {
        case .confirmed:
            return String(localized: "The request was signed and confirmed on Dash Platform.", comment: "DashConnect sign")
        case .alreadyDone:
            return String(localized: "You approved this request before, and it was confirmed on Dash Platform. Nothing was signed again.", comment: "DashConnect sign")
        case .pending:
            return String(
                localized: "The request was signed and sent, but the wallet does not know the result yet. It may still go through. Checking again never does it twice.",
                comment: "DashConnect sign")
        case .notSent:
            return String(localized: "You approved this request, but it did not reach Dash Platform. Nothing was done, and it is safe to try again.", comment: "DashConnect sign")
        case .stale:
            return String(
                localized: "Something else changed your identity in the meantime. Go back to the app and try again.",
                comment: "DashConnect sign: a used nonce or an old revision")
        case .insufficientCredits:
            return String(localized: "Your identity's balance cannot pay for this request. Nothing was done.", comment: "DashConnect sign")
        case .rejected:
            return String(
                localized: "Nothing was done. If the app cannot fix it, this is the reason to give its support.",
                comment: "DashConnect sign: Platform refused a request; its reason, in English, is shown under this")
        case .refused(_, let reason):
            return reason
        }
    }

    /// Platform's own words, for the app's developer more than for the user.
    private static func detail(of result: AppSignViewModel.Result) -> String? {
        if case .rejected(let message) = result { return message }
        return nil
    }
}

/// The request before the user has decided: what it does, who signs it and
/// how long it stays valid.
private struct AppSignApproval: View {
    @ObservedObject var viewModel: AppSignViewModel
    let approval: AppSignViewModel.Approval

    private static let fieldsId = "decoded fields"

    private var description: AppSignDescription { approval.description }

    var body: some View {
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(String(localized: "Sign a request", comment: "DashConnect sign: the sheet's title"))
                                .dashFont(.title1)
                                .foregroundColor(Color.dash.primaryText)
                                .accessibilityAddTraits(.isHeader)
                            Text(String(localized: "Approve only if you started this yourself.", comment: "DashConnect sign"))
                                .dashFont(.subhead)
                                .foregroundColor(Color.dash.secondaryText)
                            Text(origin)
                                .dashFont(.footnote)
                                .foregroundColor(Color.dash.tertiaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        cautions
                        if description.actions.count > 1 || description.actions.first?.title != description.title {
                            Text(description.title)
                                .dashFont(.title2)
                                .foregroundColor(Color.dash.primaryText)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(Array(description.actions.enumerated()), id: \.offset) { _, action in
                            actionCard(action)
                        }
                        if let funding = approval.funding {
                            AppSignFundingCard(
                                funding: funding, source: $viewModel.topUpSource, isEnabled: !viewModel.isApproving)
                        }
                        senderCard
                        signerCard
                        if !description.decodedFields.isEmpty {
                            decodedFields.id(Self.fieldsId)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                }
                // Room under the content for the toast, so nothing stays under it.
                .contentMargins(.bottom, viewModel.note == nil ? 0 : 72, for: .scrollContent)
                .dashConnectErrorToast(viewModel.note, onDismiss: { viewModel.note = nil })

                footer(scroll)
            }
        }
    }

    @ViewBuilder private var cautions: some View {
        if approval.effects.risk.level > .normal {
            AppSignRiskCard(risk: approval.effects.risk)
        }
        if approval.effects.involvesMasterKey {
            SystemMessageView(
                title: String(localized: "This changes who controls your identity.", comment: "DashConnect sign: a request that involves a master key"),
                subtitle: String(localized: "Whoever holds a master key can take over your identity.", comment: "DashConnect sign: a request that involves a master key"),
                backgroundColor: Color.dash.redAlpha10)
        }
        if description.feeIncrease > 0 {
            SystemMessageView(
                title: String(localized: "The app raised the network fee", comment: "DashConnect sign"),
                subtitle: String(
                    localized: "You pay \(String(description.feeIncrease))% more than the usual processing fee.",
                    comment: "DashConnect sign: the placeholder is a whole number"),
                backgroundColor: Color.dash.yellowAlpha10)
        }
    }

    /// One thing the request does.
    private func actionCard(_ action: AppSignDescription.Action) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(action.title)
                .dashFont(.headline)
                .foregroundColor(Color.dash.primaryText)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, action.lines.isEmpty ? 12 : 0)
            ForEach(Array(action.lines.enumerated()), id: \.offset) { _, line in
                AppSignDetailRow(line: line, profile: line.identity.flatMap { viewModel.profiles[$0] })
            }
        }
        .modifier(AppSignCard())
    }

    /// What the words above leave out, as the SDK decoded it. Never folded:
    /// the user has to have had it on screen before approving.
    private var decodedFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Decoded fields", comment: "DashConnect sign: the raw content of a request"))
                    .dashFont(.headline)
                    .foregroundColor(Color.dash.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(String(localized: "The exact content of the request, as your wallet reads it.", comment: "DashConnect sign"))
                    .dashFont(.footnote)
                    .foregroundColor(Color.dash.secondaryText)
            }
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(Array(description.decodedFields.enumerated()), id: \.offset) { _, fields in
                    if let title = fields.title {
                        Text(title)
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.primaryText)
                            .padding(.top, 8)
                    }
                    ForEach(Array(fields.lines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .modifier(AppSignExactText())
                            .foregroundColor(Color.dash.primaryText)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Color.clear
                    .frame(height: 1)
                    .onScrollVisibilityChange { isVisible in
                        if isVisible { viewModel.decodedFieldsWereSeen() }
                    }
                    .accessibilityHidden(true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.dash.gray300Alpha20, lineWidth: 2))
    }

    /// How the request came and where it leads, before anything else: the card
    /// with the rest of what it claims is further down.
    private var origin: String {
        switch (approval.carrier, approval.claimedHost) {
        case (.link, let host?):
            return String(
                localized: "It came as a link and wants to return to \(host).",
                comment: "DashConnect sign: under the sheet's title; the placeholder is a website, e.g. yap.pr")
        case (.link, nil):
            return String(localized: "It came as a link that names no website.", comment: "DashConnect sign: under the sheet's title")
        case (.scanned, let host?):
            return String(
                localized: "It came as a code and names the website \(host).",
                comment: "DashConnect sign: under the sheet's title; the placeholder is a website, e.g. yap.pr")
        case (.scanned, nil):
            return String(localized: "It came as a code that names no website.", comment: "DashConnect sign: under the sheet's title")
        }
    }

    /// Who asks, in the request's own words: the wallet cannot check any of it.
    private var senderCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Who is asking", comment: "DashConnect sign: over what the request says about the app that sent it"))
                    .dashFont(.headline)
                    .foregroundColor(Color.dash.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(String(
                    localized: "This is what the request says. The wallet cannot check it.",
                    comment: "DashConnect sign: over what the request says about the app that sent it"))
                    .dashFont(.footnote)
                    .foregroundColor(Color.dash.secondaryText)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            if let appId = approval.claimedAppId {
                AppSignClaimedIdRow(
                    title: String(localized: "App ID, as the request claims", comment: "DashConnect sign: an app id the wallet cannot check"),
                    id: appId)
            }
            if let host = approval.claimedHost {
                DashConnectDetailLine(
                    title: String(localized: "Return link", comment: "DashConnect sign: the website the request wants to go back to"), value: host)
            }
            DashConnectDetailLine(
                title: String(localized: "Received as", comment: "DashConnect sign: how the request reached the wallet"),
                value: approval.carrier == .link
                    ? String(localized: "A link", comment: "DashConnect sign: how the request reached the wallet")
                    : String(localized: "A scanned or pasted code", comment: "DashConnect sign: how the request reached the wallet"))
        }
        .modifier(AppSignCard())
    }

    private var signerCard: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let name = approval.identityName {
                DashConnectDetailLine(title: String(localized: "Signs as", comment: "DashConnect sign: the identity that signs"), value: name)
            }
            DashConnectDetailLine(
                title: String(localized: "Identity", comment: "DashConnect"),
                value: DashConnectIdentifierFormatting.truncateMiddle(approval.identityId))
            DashConnectDetailLine(
                title: String(localized: "Signing key", comment: "DashConnect sign"),
                value: String(
                    localized: "Key \(String(approval.key.id)), \(AppSignDescription.name(of: approval.key.purpose)), \(AppSignDescription.name(of: approval.key.securityLevel))",
                    comment: "DashConnect sign: a key's number, what it is for and its security level, e.g. Key 3, Authentication, Critical"))
            TimelineView(.periodic(from: .now, by: 5)) { context in
                DashConnectDetailLine(
                    title: String(localized: "Request expires", comment: "DashConnect sign"),
                    value: AppSignViewModel.expiryText(approval.expiresAt, now: context.date))
            }
        }
        .modifier(AppSignCard())
    }

    private func footer(_ scroll: ScrollViewProxy) -> some View {
        VStack(spacing: 10) {
            if viewModel.isApproving, viewModel.topUp != nil {
                Text(String(
                    localized: "Topping up your identity first. This can take a minute.",
                    comment: "DashConnect sign: shown while the identity's top-up runs"))
                    .dashFont(.footnote)
                    .foregroundColor(Color.dash.secondaryText)
                    .multilineTextAlignment(.center)
            }
            if viewModel.hasSeenDecodedFields {
                DashUIKit.DashButton(
                    text: String(localized: "Approve", comment: "DashConnect"),
                    isEnabled: viewModel.canApprove, isLoading: viewModel.isApproving,
                    fillsWidth: true, size: .large,
                    style: approval.effects.risk.level == .critical ? .filledRed : .filledBlue, action: viewModel.approve)
            } else {
                // In Approve's place until everything has been on screen.
                DashUIKit.DashButton(
                    text: String(localized: "Read the decoded fields to approve", comment: "DashConnect sign: scrolls to the raw content of a request"),
                    fillsWidth: true, size: .large, style: .tintedBlue,
                    action: { withAnimation { scroll.scrollTo(Self.fieldsId, anchor: .top) } })
            }
            DashUIKit.DashButton(
                text: String(localized: "Deny", comment: "DashConnect"),
                isEnabled: !viewModel.isApproving,
                fillsWidth: true, size: .large, style: .tintedGray, action: { viewModel.decline() })
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 20)
    }
}

/// Text whose every character counts: an id, or a request's decoded fields.
private struct AppSignExactText: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(.footnote, design: .monospaced))
            // "No linguistic content": at large text sizes a long word would
            // otherwise be broken with a hyphen it does not have.
            .typesettingLanguage(.init(identifier: "zxx"))
    }
}

private struct AppSignProgress: View {
    let text: String
    var detail: String?

    var body: some View {
        VStack(spacing: 20) {
            LoadingIllustration()
            VStack(spacing: 6) {
                Text(text)
                    .dashFont(detail == nil ? .subhead : .headline)
                    .foregroundColor(detail == nil ? Color.dash.secondaryText : Color.dash.primaryText)
                if let detail {
                    Text(detail)
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
            .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private enum AppSignIllustration {
    case none, success, waiting, error
}

/// An illustration, what happened, and what the user can do about it. With a
/// `returnHost`, one of the buttons returns there, and a caution says so.
private struct AppSignOutcomeView<Buttons: View>: View {
    let illustration: AppSignIllustration
    let title: String
    let text: String
    var detail: String?
    let returnHost: String?
    @ViewBuilder let buttons: () -> Buttons

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    picture
                    VStack(spacing: 6) {
                        Text(title)
                            .dashFont(.title1)
                            .foregroundColor(Color.dash.primaryText)
                            .accessibilityAddTraits(.isHeader)
                        Text(text)
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.secondaryText)
                        if let detail {
                            Text(detail)
                                .modifier(AppSignExactText())
                                .foregroundColor(Color.dash.secondaryText)
                                .textSelection(.enabled)
                                .padding(.top, 6)
                        }
                    }
                    .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.top, illustration == .none ? 0 : 40)
                .padding(.bottom, 8)
            }
            .scrollIndicatorsFlash(onAppear: true)

            VStack(spacing: 10) {
                if let returnHost {
                    Text(String(
                        localized: "This wallet does not know this app and cannot confirm where \(returnHost) leads. Open it only if you started this there.",
                        comment: "DashConnect sign: over the button that returns to the app; the placeholder is a website, e.g. yap.pr"))
                        .dashFont(.footnote)
                        .foregroundColor(Color.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 4)
                }
                buttons()
            }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
        }
    }

    @ViewBuilder private var picture: some View {
        switch illustration {
        case .none: EmptyView()
        case .success: SuccessIllustration()
        case .waiting:
            Image(systemName: "clock")
                .font(.system(size: 40, weight: .medium))
                .foregroundColor(Color.dash.blue)
                .frame(width: 90, height: 90)
                .background(Circle().fill(Color.dash.blueAlpha5))
                .accessibilityHidden(true)
        case .error: ErrorIllustration()
        }
    }
}
