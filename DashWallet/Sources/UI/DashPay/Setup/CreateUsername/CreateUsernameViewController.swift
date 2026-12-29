//
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

import UIKit
import struct SwiftDashSDK.AssetLockBuiltOutPoint
import SwiftUI
import DashUIKit

class CreateUsernameViewController: UIViewController {
    @objc var completionHandler: ((Bool) -> ())?

    /// Normalized invitation URI (see `DWInvitationLinkNormalizer`)
    /// when this form is claiming a DIP-13 invitation; nil for the
    /// regular self-funded registration.
    private let invitationURI: String?
    private let invitationAmountDuffs: UInt64?
    /// The Home card's invitation (scope + link): a claim that finishes on an
    /// existing identity removes that wallet's copy and no other.
    private let pendingInvitation: PendingInvitation?
    private let definedUsername: String?

    @objc
    init(dashPayModel: DWDashPayProtocol, definedUsername: String?) {
        // `dashPayModel` is part of the Obj-C navigation contract but
        // the SwiftUI flow drives registration straight through
        // `DWIdentityRegistrationBridge` / the coordinator, so it is
        // not stored here.
        self.invitationURI = nil
        self.invitationAmountDuffs = nil
        self.pendingInvitation = nil
        self.definedUsername = definedUsername
        super.init(nibName: nil, bundle: nil)
    }

    /// Invitation claim from the Home card: the invitation was validated
    /// there, so what it funds (and so which usernames it pays for) is
    /// already known.
    init(invitation: PendingInvitation, invitationURI: String, invitationAmountDuffs: UInt64) {
        self.invitationURI = invitationURI
        self.invitationAmountDuffs = invitationAmountDuffs
        self.pendingInvitation = invitation
        self.definedUsername = nil
        super.init(nibName: nil, bundle: nil)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()

        self.view.backgroundColor = UIColor.dw_secondaryBackground()

        // Unwinding is shared; reporting an outcome is not. `finish` ends a
        // registration whose result is known here, `handOffToStatusRow` leaves
        // a running one to the More row without claiming anything about it.
        let leaveFlow: (_ showMore: Bool) -> Void = { [weak self] showMore in
            guard let self else { return }
            let navigationController = self.navigationController
            #if DASHPAY
            let mainTabController = self.tabBarController as? MainTabbarController
            #endif
            // Pop the whole registration stack, not one level, so a finished
            // registration never lands back on a screen that led into it.
            // Every push site roots this flow at a tab's own screen, so
            // unwinding to that root is the correct destination for all of
            // them (Home for the home/deep-link entries, More for the menu).
            navigationController?.popToRootViewController(animated: true)
            #if DASHPAY
            // A submitted request is reported on More, so that is where the
            // flow ends regardless of which tab it started from. Selected
            // after the pop, so the tab arrives at its own root rather than
            // mid-stack.
            if showMore {
                mainTabController?.showMore()
            }
            if let transitionCoordinator = navigationController?.transitionCoordinator {
                transitionCoordinator.animate(alongsideTransition: nil) { _ in
                    mainTabController?.applyPendingDashPayTabReconfiguration()
                }
            } else {
                mainTabController?.applyPendingDashPayTabReconfiguration()
            }
            #endif
        }

        let content = CreateUsernameView(
            invitationURI: invitationURI,
            invitationAmountDuffs: invitationAmountDuffs,
            pendingInvitation: pendingInvitation,
            definedUsername: definedUsername,
            finish: { [weak self] in
                leaveFlow(false)
                self?.completionHandler?(true)
            },
            handOffToStatusRow: { leaveFlow(true) },
            // One level, not the whole stack: this is the plain "go back to
            // where I came from" gesture the UIKit bar used to provide.
            onBack: { [weak self] in
                self?.navigationController?.popViewController(animated: true)
            })
        let swiftUIController = UIHostingController(rootView: content)
        swiftUIController.view.backgroundColor = UIColor.dw_secondaryBackground()
        self.dw_embedChild(swiftUIController)
    }
}

// MARK: - NavigationBarDisplayable

/// The screen carries its own `DashUIKit.NavigationBar`, so the stack's bar
/// would be a second, differently styled back button above it.
///
/// This protocol, not `setNavigationBarHidden` in `viewWillAppear`:
/// `BaseNavigationController.willShow` reads `isNavigationBarHidden` on every
/// push and pop, so a call made here is overwritten by whatever that read
/// returns — which is how the two back buttons ended up on screen together.
extension CreateUsernameViewController: NavigationBarDisplayable {
    var isNavigationBarHidden: Bool { true }
}

struct CreateUsernameView: View {
    @StateObject private var viewModel = CreateUsernameViewModel()
    /// Requests focus on the username field rather than holding it: the field
    /// owns the `@FocusState` and mirrors this flag both ways. Setting it false
    /// is how the screen gets the keyboard out of the way before presenting a
    /// sheet or the PIN prompt.
    @State private var isTextInputFocused: Bool = false
    @State private var inProgress: Bool = false
    /// False once the screen has left, so a deferred step does not run on it.
    @State private var isOnScreen = false
    @State private var screenLockedAfterAuth: Bool = false
    /// Funding source for the SwiftDashSDK identity registration.
    ///
    /// Chosen a screen earlier, on the Join DashPay sheet's privacy page, and
    /// adopted on appear; this screen has no picker of its own. For the paths
    /// that skip that page (invitation, recovery, a retry from the Home row)
    /// `syncFundingSourceToViableSource()` pins the first viable source in
    /// privacy-descending order (Shielded → Platform → Core; without advanced
    /// mode, Shielded → Core → Platform). It is the form's pick, not always
    /// the source that pays: right before paying, `performSubmit` asks about a
    /// source that can cover the names submitted (`sourceToName`, gated by
    /// `CreateUsernameViewModel.fundingSourceNeedsConfirmation`), and writes
    /// `payingSource(agreed:)` into
    /// `DWIdentityRegistrationBridge.shared.preferredFundingSource`.
    @State private var fundingSource: DWIdentityFundingSource = .core
    /// The top-up a plain name needs from an existing identity, waiting on the
    /// user's answer to the amount alert. nil when no alert is up.
    @State private var pendingPlainTopUp: PlainTopUp?

    /// The amount alert's figure and the source it names, captured when it is
    /// shown so Confirm agrees to what the user read.
    private struct PlainTopUp {
        let duffs: UInt64
        let source: DWIdentityFundingSource
    }
    @State private var showPlainTopUp = false
    /// The priced top-up from Shielded, waiting on the user's answer. Kept
    /// after dismissal, like `sourceQuestion`.
    @State private var shieldedTopUpQuestion: ShieldedTopUpQuestion?
    @State private var showShieldedTopUp = false

    private struct ShieldedTopUpQuestion {
        let price: CreateUsernameViewModel.ShieldedTopUpPrice
        let temporaryUsername: String?
    }
    /// The refusal `UnfinishedLocksWarningSheet` is up for.
    @State private var unfinishedLocksRefusal: UnfinishedLocksRefusal?
    /// The refused payment was the purchase of the listed name, which starts
    /// again at its own step; anything else starts again at Continue.
    @State private var refusedPurchase = false
    /// The paid registration lock the user chose to finish in that sheet: the
    /// submission it starts resumes this lock instead of paying.
    @State private var resumingLock: AssetLockBuiltOutPoint?
    /// The sheet's choice waits for the name's check, which a form opened
    /// again from the status row is still running.
    @State private var continuesOnceChecked = false
    /// The funding-source question (`fundingSourceNeedsConfirmation`): the source
    /// it names and the submission it gates. Kept after dismissal so the alert
    /// keeps its title while it animates out.
    @State private var sourceQuestion: SourceQuestion?
    @State private var showSourceQuestion = false

    private struct SourceQuestion {
        let source: DWIdentityFundingSource
        let temporaryUsername: String?
    }

    /// True once a choice made by the user has been adopted; auto-pinning
    /// then leaves the selection alone, even once it can no longer pay.
    @State private var didUserPickFundingSource: Bool = false
    /// Tracks the contested-name confirmation sheet. Continue routes
    /// through this sheet (instead of submitting directly) when the
    /// typed name is contested-eligible — `viewModel.isContestedCandidate`.
    /// Besides acknowledging the vote wait, the sheet prompts for a
    /// non-contested temporary username registered in the same flow.
    /// Step 1 of the contested submission: confirm the requested name, its
    /// cost and that it cannot be changed.
    @State private var showConfirmRequest: Bool = false
    /// Step 2, shown only when no instant companion has been named yet: the
    /// offer to register one.
    @State private var showCreateInstantOffer: Bool = false
    /// Step 3: the form itself is naming the instant companion. Android
    /// returns to its request screen for this; the same screen does it here,
    /// with the companion's own field and validation.
    @State private var isNamingInstantUsername: Bool = false
    /// Step 0 of a contested submission: the offer to publish a
    /// proof-of-identity link before the request goes out. Android asks the
    /// same thing on Continue, and a link only counts while the vote is open.
    @State private var showVerifyOffer: Bool = false
    /// The screen that captures the link.
    @State private var showVerifyIdentity: Bool = false

    /// What to do once the sheet that asked for it has actually left the
    /// screen.
    ///
    /// Nothing here may run while a sheet is still up or mid-dismissal: the
    /// PIN host cannot be presented over one, and `PinPromptPresenter` resolves
    /// the rejected attempt as `.failed` after its 0.5 s watchdog — the form
    /// then reported "Authentication failed" for a prompt the user never saw
    /// (`🔐 PINPROMPT :: presentation rejected`). Presenting the next sheet
    /// straight from the previous one's button races the same animation.
    @State private var sheetFollowUp: SheetFollowUp?

    /// The three things a sheet in this flow can hand back.
    private enum SheetFollowUp: Equatable {
        case verifyIdentity
        case confirmRequest
        case offerInstantUsername
        case nameInstantUsername
        case submit(temporaryUsername: String?)
    }
    /// The voting explainer, opened from the contested disclosure's
    /// "See details". Explains and closes; it starts nothing.
    @State private var showVotingInfo: Bool = false
    /// Companion ("temporary") username that the completed contested
    /// submission actually registered — read by `votingSubmittedMessage`
    /// (the live `viewModel.temporaryUsername` field must not be read
    /// there: the sheet is gone and its state can be edited or reset).
    @State private var registeredTemporaryUsername: String? = nil
    /// Companion username that was requested but failed to register —
    /// the contested submission itself succeeded, so the voting alert
    /// carries the partial-outcome note instead of an error popup.
    @State private var failedTemporaryUsername: String? = nil
    /// Tracks the buy-listed-name confirmation alert; the button routes
    /// here when `viewModel.canPurchaseListedNameDirectly`.
    @State private var showPurchaseConfirmation: Bool = false
    /// Terminal success alert of a direct listing purchase; OK finishes
    /// the flow like a completed registration.
    @State private var showPurchaseSuccess: Bool = false
    @State private var purchaseCompletionMessage: String?
    @State private var identityLoadTimedOut = false
    @State private var identityLoadAttempt = 0
    /// The name captured when the purchase started — the text field stays
    /// editable across the PIN gate + funding + purchase, so the success
    /// alert must not read the live field.
    @State private var purchasedUsername: String = ""
    /// Drives the success alert shown when registration reaches the
    /// terminal `.completed` phase. OK dismisses the screen.
    @State private var showSuccess: Bool = false
    @State private var showVotingSubmitted: Bool = false
    @State private var showUsernameTypesInfo: Bool = false
    /// Non-nil drives the error alert; holds the coordinator's
    /// human-readable failure message. OK clears it and keeps the
    /// screen up so the user can edit or retry.
    @State private var registrationErrorMessage: String? = nil
    /// The Core asset lock `CoreCoinConsolidationSheet` is up for: the
    /// registration or purchase was refused over the input limit, before
    /// anything was sent.
    @State private var coinConsolidationCheck: AssetLockInputLimit.Check? = nil
    /// Set for a submission stopped before anything was sent, whose alert
    /// must not read "Registration failed".
    @State private var registrationRefusalTitle: String? = nil
    /// Post-claim contact-request failure. The username IS registered
    /// at this point — the alert reports the failed request and its OK
    /// finishes the flow (the request is re-sendable from Contacts).
    @State private var inviterContactErrorMessage: String? = nil
    /// How the request to the inviter ended when it did not simply go out.
    @State private var inviterContactNotice: ContactActionNotice? = nil
    /// The inviter, whose contact request the user has to agree to pay for.
    @State private var inviterToReview: DashPayUserLink? = nil
    @State private var showInviterReviewQuestion = false
    @State private var showInviterReview = false
    /// Normalized invitation URI when claiming (invitation mode); nil
    /// for the regular self-funded registration.
    var invitationURI: String? = nil
    /// What the invitation funds; nil when unknown.
    var invitationAmountDuffs: UInt64? = nil
    /// The Home card's invitation this claim is for (scope + link).
    var pendingInvitation: PendingInvitation? = nil
    /// Username prefill carried by the deep link (`definedUsername`).
    var definedUsername: String? = nil
    var finish: () -> Void
    /// Leaves the flow WITHOUT reporting an outcome. A handoff happens while
    /// the registration is still running — `preparingKeys`/`inFlight`, before
    /// payment has even settled — so routing it through `finish` showed
    /// "Username was successfully requested" for an attempt that can still
    /// fail, and the later failure would arrive only on the Home row,
    /// contradicting a HUD the user had already seen.
    var handOffToStatusRow: () -> Void
    /// Pops this screen. Wired to the `NavigationBar`'s back element, which
    /// replaced the UIKit bar's own button.
    var onBack: () -> Void = {}
    /// The bar's leading element while the main form is showing: `.back` when
    /// pushed, `.close` when the form is the root of a cover. The instant-name
    /// pass always shows `.back`, since it returns to the form.
    var leadingElement: DashUIKit.NavigationBarElement = .back

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    (isNamingInstantUsername ? .back : leadingElement).button(action: goBack)
                })

            // The companion pass replaces the form rather than sitting under it:
            // it asks for a different name, by different rules, and the requested
            // one is already confirmed by the time it appears.
            if isNamingInstantUsername {
                instantUsernameForm
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        DashUIKit.TopIntroView(
                            title: String(localized: "Create username",
                                comment: "DashPay › Create username: screen title and button that starts creating a DashPay username. Create is a verb."),
                            mainDescription: String(localized: "Please note that you will not be able to change it in the future",
                                comment: "DashPay › Create username: text under the screen title; it = the username."))
                            .padding(.top, 12)

                        usernameCard
                            .padding(.top, 20)

                        // Taken-but-listed pointer: the owner has put the name up for
                        // sale in the Username Marketplace, so "taken" isn't the end
                        // of the road — affordable listings under the direct-purchase
                        // ceiling are buyable right here via the Buy button below.
                        if let salePriceCredits = viewModel.takenNameSalePriceCredits {
                            forSaleHint(priceCredits: salePriceCredits)
                                .padding(.top, 20)
                        }

                        if viewModel.isIdentityLoading {
                            SwiftUI.ProgressView(String(localized: "Loading identity…",
                                comment: "DashPay › Create username and the username banner on Home: status while the wallet's identity (account) loads."))
                                .padding(.top, 20)
                        } else if viewModel.hasPendingRegistrationRecovery {
                            registrationRecoveryBanner
                                .padding(.top, 20)
                        }

                        // Invitation-claim mode: the voucher funds the registration,
                        // so the shielded readiness hint and the funding-source
                        // picker below don't apply and stay hidden. A short banner
                        // states the funding instead.
                        if viewModel.isInvitationMode {
                            invitationFundingBanner
                                .padding(.top, 20)
                        }

                        DashButton(
                            text: primaryButtonText,
                            isEnabled: canStart && !screenLockedAfterAuth,
                            isLoading: inProgress
                        ) {
                            isTextInputFocused = false

                            // `viewModel.uiState.canContinue` is only true after
                            // `checkIfBlocked` flips `usernameBlockedRule` to
                            // `.valid`, so the registration branches are gated on the
                            // same condition. A taken-but-listed name never reaches
                            // `.valid`; its buyable state enables the button through
                            // `canPurchaseListedNameDirectly` and routes to the
                            // purchase confirmation instead.
                            //
                            // Contested-name submissions go through a confirmation
                            // sheet first so the user explicitly acknowledges the
                            // voting wait and the locked Dash. Non-contested names
                            // submit directly.
                            resumingLock = nil
                            continuesOnceChecked = false
                            beginContinue()
                        }
                        .padding(.top, 20)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onDisappear { isOnScreen = false }
        .onAppear {
            isOnScreen = true
            isTextInputFocused = true
            // Restores an interrupted registration's draft and clears the
            // per-visit availability cache. Its only other caller waits on
            // `isIdentityLoading`, which is already false for a loaded
            // identity — so without this the recovery form opened empty and a
            // DPNS verdict from an earlier visit was reused unchecked.
            // Invitation mode first: it decides which names are allowed, and
            // no draft from an earlier registration is restored into it.
            if let invitationURI {
                viewModel.configureInvitationMode(uri: invitationURI, amountDuffs: invitationAmountDuffs, invitation: pendingInvitation)
            }
            viewModel.refreshRegistrationRecoveryState()
            viewModel.refreshNetworkCosts()
            if let definedUsername, !definedUsername.isEmpty, viewModel.username.isEmpty {
                viewModel.username = definedUsername
            }
            // The funding source is chosen on the Join DashPay sheet's privacy
            // page, one screen back. Adopting it counts as an explicit pick, so
            // the auto-pinning below leaves it alone. An invitation claim never
            // passes that page — the voucher pays — so a pick left over from an
            // earlier sheet is dropped rather than adopted.
            if invitationURI != nil {
                CreateUsernameViewModel.discardChosenFundingSource()
            } else if let chosen = viewModel.consumeChosenFundingSource() {
                fundingSource = chosen
                didUserPickFundingSource = true
            }
            // Paths that never pass that page — an invitation claim, a
            // recovery, a retry from the Home row — arrive with no choice, so
            // pin to the highest-priority viable source rather than defaulting
            // to Core on a wallet that has no Core balance.
            syncFundingSourceToViableSource()
            // An attempt handed off to the status row and refused there.
            if let refusal = viewModel.lastUnfinishedLocksRefusal {
                isTextInputFocused = false
                refusedPurchase = false
                unfinishedLocksRefusal = refusal
            }
        }
        .onChange(of: fundingSource) { source in
            // The cost rule is judged against the source that will pay, so the
            // model has to be told which one that is.
            viewModel.setActiveFundingSource(source)
        }
        .task(id: "\(viewModel.isIdentityLoading)-\(identityLoadAttempt)") {
            for _ in 0..<20 {
                guard viewModel.isIdentityLoading else { return }
                do { try await Task.sleep(nanoseconds: 250_000_000) }
                catch { return }
                viewModel.refreshRegistrationRecoveryState()
            }
            identityLoadTimedOut = viewModel.isIdentityLoading
        }
        .alert(String(localized: "Identity is still loading",
            comment: "DashPay › Create username: alert title when the wallet's identity (Dash network account) did not load in time."), isPresented: $identityLoadTimedOut) {
            Button(String(localized: "Retry", comment: "Button, a verb: try the failed action again.")) {
                DWCurrentUserIdentityInfo.shared.retryNameRefresh()
                viewModel.refreshRegistrationRecoveryState()
                identityLoadAttempt += 1
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) { }
        } message: {
            Text(String(localized: "Wait for the wallet and network to finish loading, then retry. No registration has been sent.",
                comment: "DashPay › Create username: text of the alert 'Identity is still loading'."))
        }
        .onChange(of: viewModel.hasMinimumRequiredCoreBalance) { _ in
            syncFundingSourceToViableSource()
        }
        .onChange(of: viewModel.hasMinimumRequiredPlatformBalance) { _ in
            syncFundingSourceToViableSource()
        }
        .onChange(of: viewModel.shieldedReadiness) { _ in
            syncFundingSourceToViableSource()
        }
        .onChange(of: viewModel.hasPendingRegistrationRecovery) { _ in
            syncFundingSourceToViableSource()
        }
        .onChange(of: viewModel.identityTopUpDuffs) { _ in
            // Whether Shielded can pay turns on the existing identity's
            // shortfall, which moves without the readiness snapshot changing.
            syncFundingSourceToViableSource()
        }
        .onChange(of: viewModel.shieldedTopUpCapacity) { _ in
            syncFundingSourceToViableSource()
        }
        .sheet(isPresented: $showVotingInfo) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                fallback: 600
            ) {
                VotingInfoScreen(
                    action: { showVotingInfo = false },
                    buttonLabel: String(localized: "Close", comment: "DashPay › Create username › Voting info sheet: button that closes the sheet. Verb."))
            }
        }
        .sheet(isPresented: $showVerifyOffer, onDismiss: runSheetFollowUp) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                showsCloseButton: false,
                fallback: 420
            ) {
                VerifyIdentityOfferSheet(
                    onVerify: {
                        sheetFollowUp = .verifyIdentity
                        showVerifyOffer = false
                    },
                    onSkip: {
                        // Skip is an answer, not a postponement: whatever was
                        // captured for this label in an earlier pass must not
                        // be published behind it.
                        clearPendingVerification()
                        sheetFollowUp = .confirmRequest
                        showVerifyOffer = false
                    })
            }
        }
        .sheet(isPresented: $showVerifyIdentity, onDismiss: runSheetFollowUp) {
            // Full height, not self-sizing: the screen has a text field, and a
            // self-sizing sheet lays its content out at a fixed ideal height, so
            // nothing can scroll out from under the keyboard.
            DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                VerifyIdentityScreen(
                    username: viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines),
                    onConfirmed: { url in
                        // The link travels with the submission and is published
                        // by the coordinator once the identity exists — no
                        // second PIN, same as Android.
                        DWIdentityRegistrationBridge.shared.setPendingVerificationURL(
                            url,
                            forLabel: viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines))
                        sheetFollowUp = .confirmRequest
                        showVerifyIdentity = false
                    })
            }
        }
        .sheet(isPresented: $showConfirmRequest, onDismiss: runSheetFollowUp) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                showsCloseButton: false,
                fallback: 520
            ) {
                ConfirmUsernameRequestSheet(
                    kind: isNamingInstantUsername ? .instant : .requested,
                    username: isNamingInstantUsername
                        ? viewModel.temporaryField.trimmedText
                        : viewModel.username,
                    amountDuffs: confirmationAmountDuffs,
                    // Only the contested request spends a contest fee; the
                    // instant companion is an ordinary registration.
                    showsContestFeeNote: !isNamingInstantUsername,
                    identityPaidContestFeeDuffs:
                        !isNamingInstantUsername && existingIdentityTopUpDuffs(nameCount: 1) != nil
                            ? viewModel.contestedFee.fundDuffs
                            : nil,
                    onConfirm: { confirmRequestAccepted() })
            }
        }
        .sheet(isPresented: $showCreateInstantOffer, onDismiss: runSheetFollowUp) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                showsCloseButton: false,
                fallback: 480
            ) {
                CreateInstantUsernameSheet(
                    onCreate: {
                        sheetFollowUp = .nameInstantUsername
                        showCreateInstantOffer = false
                    },
                    onDecline: {
                        // The contested request alone, as confirmed a step ago
                        // — submitted once this sheet is out of the way.
                        sheetFollowUp = .submit(temporaryUsername: nil)
                        showCreateInstantOffer = false
                    })
            }
        }
        .alert(
            String(localized: "Buy username",
                comment: "DashPay › Create username: title of the alert that asks the user to confirm buying a username another user has listed for sale."),
            isPresented: $showPurchaseConfirmation
        ) {
            Button(String(localized: "Buy", comment: "Create username › Buy username alert: confirm button, a verb: buy this username from its owner.")) {
                // The purchase asks for the PIN; see `afterAlertDismissal`.
                afterAlertDismissal { performPurchase() }
            }
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) { }
        } message: {
            Text(String(localized: "“\(viewModel.username)” will be purchased for \(((viewModel.takenNameSalePriceCredits ?? 0) / 1_000).dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash. The price is paid from your wallet balance.",
                comment: "DashPay › Create username › Buy username alert: message. First %@ = the username, second %@ = the price as a number (e.g. 0.25)."))
        }
        .alert(
            String(localized: "Username request completed", comment: "DashPay › Create username: title of the alert after the user bought a listed username."),
            isPresented: $showPurchaseSuccess
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) { finish() }
        } message: {
            Text(purchaseCompletionMessage ?? String(localized: "“\(purchasedUsername)” is now your username.",
                comment: "DashPay › Create username: text of the alert after the user bought a listed username. %@ = the username."))
        }
        .alert(
            String(localized: "Username registered", comment: "DashPay › Create username: title of the alert after a username was registered."),
            isPresented: $showSuccess
        ) {
            if let inviter = viewModel.invitationInviterUsername {
                // Invitation claim with a known inviter: offer the
                // contact-bootstrap (mirrors Android, where the request
                // is sent after registration; here the user opts in).
                Button(String(localized: "Add \(inviter) as a contact",
                    comment: "DashPay › Create username › Username registered: button; send a contact request to the inviter. %@ = the inviter's username.")) {
                    sendInviterContactRequest(inviter)
                }
                Button(String(localized: "Not now", comment: ""), role: .cancel) { finish() }
            } else {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) { finish() }
            }
        } message: {
            if viewModel.invitationInviterUsername != nil {
                Text(String(localized: "“\(viewModel.username)” has been registered. Send a contact request to the person who invited you?",
                    comment: "DashPay › Create username: text of the alert 'Username registered' after using an invitation. %@ = the new username."))
            } else {
                Text(String(localized: "“\(viewModel.username)” has been registered.",
                    comment: "DashPay › Create username: text of the alert 'Username registered'. %@ = the new username."))
            }
        }
        .alert(
            sourceQuestion.map { Self.sourceQuestionTitle($0.source) } ?? "",
            isPresented: $showSourceQuestion,
            presenting: sourceQuestion
        ) { question in
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                abandonSubmission()
            }
            Button(String(localized: "Continue", comment: "Button, a verb: go on to the next step.")) {
                afterAlertDismissal {
                    // The source the alert named, not the auto-pick, which may
                    // have moved while it was up; performSubmit checks it can pay.
                    performSubmit(temporaryUsername: question.temporaryUsername, agreedSource: question.source)
                }
            }
        } message: { _ in
            Text(String(
                localized: "Any Dash this request needs comes from this balance.",
                comment: "Usernames: confirm the funding source"))
        }
        // `presenting:` hands the amount to the buttons and the message as a
        // value, so dismissal clearing the state cannot lose what was shown.
        .alert(
            String(localized: "Top up your identity", comment: "Usernames: plain name on an existing identity"),
            isPresented: $showPlainTopUp,
            presenting: pendingPlainTopUp
        ) { topUp in
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                pendingPlainTopUp = nil
                abandonSubmission()
            }
            Button(String(localized: "Confirm", comment: "DashPay › Create username: button in the alert that agrees to move Dash to the identity before registering. Verb.")) {
                viewModel.captureConfirmedTopUp(shownDuffs: topUp.duffs, isCompanionPass: false)
                pendingPlainTopUp = nil
                // The alert named the source; agreeing to it is the answer to
                // the source question, for the source it showed.
                afterAlertDismissal { performSubmit(agreedSource: topUp.source) }
            }
        } message: { topUp in
            Text(topUpMessage(duffs: topUp.duffs, source: topUp.source))
        }
        .alert(
            String(localized: "Top up your identity", comment: "Usernames: plain name on an existing identity"),
            isPresented: $showShieldedTopUp,
            presenting: shieldedTopUpQuestion
        ) { question in
            Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {
                abandonSubmission()
            }
            Button(String(localized: "Confirm", comment: "DashPay › Create username: button in the alert that agrees to move Dash to the identity before registering. Verb.")) {
                viewModel.captureConfirmedTopUp(shownDuffs: question.price.duffs, isCompanionPass: false)
                afterAlertDismissal {
                    performSubmit(
                        temporaryUsername: question.temporaryUsername, agreedSource: .shielded,
                        confirmedShieldedTopUp: question.price)
                }
            }
        } message: { question in
            Text(topUpMessage(duffs: question.price.duffs, source: .shielded)
                + "\n\n" + Self.shieldedCostMessage(question.price))
        }
        .alert(
            String(localized: "Username submitted", comment: "DashPay › Create username: title of the alert after a username was sent to a masternode vote."),
            isPresented: $showVotingSubmitted
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) { finish() }
        } message: {
            Text(votingSubmittedMessage)
        }
        .alert(
            String(localized: "Contact request failed",
                comment: "DashPay › Create username: title of the error when the contact request to the person who sent the invitation could not be sent."),
            isPresented: Binding(
                get: { inviterContactErrorMessage != nil },
                set: { if !$0 { inviterContactErrorMessage = nil; finish() } }
            )
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) {
                inviterContactErrorMessage = nil
                finish()
            }
        } message: {
            Text(inviterContactErrorMessage ?? "")
        }
        .alert(
            inviterContactNotice?.title ?? "",
            isPresented: Binding(
                get: { inviterContactNotice != nil },
                set: { if !$0 { inviterContactNotice = nil; finish() } }
            )
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) {
                inviterContactNotice = nil
                finish()
            }
        } message: {
            Text(inviterContactNotice?.message ?? "")
        }
        .alert(
            String(localized: "Private contact request",
                comment: "DashPay › Create username: title of the alert when the contact request to the person who sent the invitation is a private one, which costs a fee."),
            isPresented: $showInviterReviewQuestion
        ) {
            Button(String(localized: "Review request",
                comment: "DashPay › Create username: button, a verb: see what the private contact request to the inviter costs before it is sent.")) {
                showInviterReview = true
            }
            Button(String(localized: "Not now", comment: ""), role: .cancel) { finish() }
        } message: {
            Text(String(localized: "A contact request to \(inviterToReview?.username ?? "") is private and paid from your Shielded balance. Nothing was sent yet.",
                comment: "DashPay › Create username: text of the alert when the contact request to the inviter costs a fee. %@ = the inviter's username. Shielded = the wallet's private balance."))
        }
        .sheet(isPresented: $showInviterReview, onDismiss: finish) {
            AddContactScreen(scannedLink: inviterToReview)
        }
        .alert(
            registrationRefusalTitle ?? String(localized: "Registration failed",
                comment: "DashPay › Create username: title of the error when the username could not be registered."),
            isPresented: Binding(
                get: { registrationErrorMessage != nil },
                set: { newValue in
                    if !newValue {
                        registrationErrorMessage = nil
                        registrationRefusalTitle = nil
                        screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
                    }
                }
            )
        ) {
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) {
                registrationErrorMessage = nil
                registrationRefusalTitle = nil
                screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
            }
        } message: {
            Text(registrationErrorMessage ?? "")
        }
        // Nothing was sent; the user submits again once the coins are combined.
        .coreCoinConsolidationSheet(check: $coinConsolidationCheck)
        .unfinishedLocksWarningSheet(
            refusal: $unfinishedLocksRefusal,
            finishRegistration: { outPoint in
                resumingLock = outPoint
                startRefusedPaymentAgain()
            },
            payAgain: {
                resumingLock = nil
                startRefusedPaymentAgain()
            })
        .onChange(of: unfinishedLocksRefusal) { refusal in
            if refusal == nil { viewModel.unfinishedLocksWarningClosed() }
        }
        .onChange(of: canStart) { canStart in
            guard canStart, continuesOnceChecked else { return }
            continuesOnceChecked = false
            beginContinue()
        }
        // Another name is another submission: it waits for Continue.
        .onChange(of: viewModel.username) { _ in continuesOnceChecked = false }
    }

    /// Label, field and the rules the field is judged by, in one card.
    ///
    /// The card is the design: the three belong together, and putting the rules
    /// on the plain background next to it read as page content rather than as
    /// feedback on what was typed. `MenuViewModifier` is that card — radius 20,
    /// secondary background, shadow at (0, 5) — so its own 6pt of inner padding
    /// plus 14 here is the design's 20pt inset.
    private var usernameCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.AddressFieldView(
                text: $viewModel.username.onOneLine { isTextInputFocused = false },
                label: String(localized: "Username", comment: "Label of a row or field with a DashPay username, the user's name on Dash Platform. A noun."),
                placeholder: String(localized: "Enter a username", comment: "DashPay › Create username: placeholder of the username text field."),
                hasError: hasUsernameError,
                isDisabled: screenLockedAfterAuth,
                // No `onScanQR`: a username has no QR form, and the field draws
                // the button only for a handler that exists.
                isFocused: $isTextInputFocused,
                // A username is short enough to clear by hand, and the rules
                // below already say when it is wrong.
                showsClearButton: false,
                isAccepted: isUsernameAccepted
            )
            .submitLabel(.done)

            if !usernameCriteria.isEmpty {
                DashUIKit.Criteria(usernameCriteria)
                    .padding(.top, 20)
            }

            // Inside the card, under the rules: the disclosure is the last
            // thing the rules have to say about the name that was typed — that
            // it is one the network votes on — not a separate remark about the
            // screen.
            if viewModel.showContestedWarning {
                contestedNameWarning
                    .padding(.top, 20)
            }

            if viewModel.isNonContestedInvitation {
                nonContestedInvitationNote
                    .padding(.top, 20)
            }
        }
        .padding(14)
        .modifier(DashUIKit.MenuViewModifier())
    }

    /// The field's error styling follows the rules below it: it turns red only
    /// once something is actually wrong with what was typed, never while a
    /// check is still running or before anything has been entered.
    private var hasUsernameError: Bool {
        let rules: [UsernameValidationRuleResult] = [
            viewModel.uiState.lengthRule,
            viewModel.uiState.allowedCharactersRule,
            viewModel.uiState.usernameBlockedRule,
        ]
        return rules.contains { Self.criterionState($0) == .failed || Self.criterionState($0) == .blocking }
    }

    /// Every rule that has something to say is satisfied, so the field drops
    /// its focus ring. Not `uiState.canContinue`: that also waits on the
    /// availability query, and the ring should go quiet as soon as what the
    /// user typed is accepted rather than when the network agrees.
    private var isUsernameAccepted: Bool {
        let rules: [UsernameValidationRuleResult] = [
            viewModel.uiState.lengthRule,
            viewModel.uiState.allowedCharactersRule,
            viewModel.uiState.costRule,
            viewModel.uiState.usernameBlockedRule,
        ]
        // A rule reported as `.hidden` has nothing to say — it is not a row on
        // screen and not a verdict to wait for. Everything else has to be met.
        let stated = rules.filter { $0 != .hidden }
        return !stated.isEmpty && stated.allSatisfy { Self.criterionState($0) == .met }
    }

    /// The rules, in the order the design lists them — **only the ones still
    /// worth reading**.
    ///
    /// Two kinds of row are left out. A rule the view model reports as
    /// `.hidden` has nothing to say, and `Criteria` has no hidden state because
    /// a silent rule should not take a row's worth of space. A rule that is
    /// **met** is dropped too: a satisfied requirement has stopped being a
    /// requirement, and keeping it on screen buries the one thing that still
    /// needs fixing among ticks. The one exception is availability: "Username
    /// available" is news rather than a requirement — the answer the user was
    /// waiting on — so it stays, as the confirmation beside Continue.
    ///
    /// Each row carries a stable `id` so a rule whose text changes (the cost
    /// line's amount, the blocked line's reason) updates in place instead of
    /// being replaced.
    private var usernameCriteria: [DashUIKit.Criterion] {
        var items: [DashUIKit.Criterion] = []

        func add(
            id: String,
            text: @autoclosure () -> String,
            rule: UsernameValidationRuleResult,
            showsWhenMet: Bool = false
        ) {
            guard rule != .hidden else { return }
            let state = Self.criterionState(rule)
            guard state != .met || showsWhenMet else { return }
            items.append(DashUIKit.Criterion(id: id, text: text(), state: state))
        }

        add(
            id: "length",
            text: String(localized: "Between 3 and 23 characters", comment: "DashPay › Create username: rule in the checklist under the username field, about the name's length."),
            rule: viewModel.uiState.lengthRule)

        add(
            id: "characters",
            text: String(localized: "Letter, numbers and hyphens only",
                comment: "DashPay › Create username: rule in the checklist under the username field; the name may contain only letters, digits and hyphens."),
            rule: viewModel.uiState.allowedCharactersRule)

        // A non-contested-only invitation: either rule makes a name
        // non-contested, so they are one requirement shown as two lines and
        // both drop out once it is met.
        add(
            id: "noncontested-length",
            text: String(localized: "Between 20 and 23 characters",
                comment: "DashPay › Create username with an invitation: rule in the checklist; a name of this length needs no masternode vote."),
            rule: viewModel.nonContestedRule)
        add(
            id: "noncontested-digits",
            text: String(localized: "Numbers 2-9",
                comment: "DashPay › Create username with an invitation: rule in the checklist; a name that contains a digit from 2 to 9 needs no masternode vote."),
            rule: viewModel.nonContestedRule)

        if viewModel.uiState.costRule == .invalid, let blocker = viewModel.shieldedCostBlocker {
            // Shielded is short of time or of notes, not of a price the
            // user can read off this line; say which. Waiting is not a
            // mistake, so only a real shortfall wears the red cross.
            let (text, state) = blocker.criterion()
            items.append(DashUIKit.Criterion(id: "cost", text: text, state: state))
        } else {
            add(
                id: "cost",
                text: CreateUsernameViewModel.minimumCostMessage(requiredDuffs: viewModel.uiState.requiredDash),
                rule: viewModel.uiState.costRule)
        }

        add(
            id: "availability",
            text: getMessageForBlockedRule(),
            rule: viewModel.uiState.usernameBlockedRule,
            showsWhenMet: true)

        return items
    }

    /// The app's validation vocabulary in the library's terms.
    ///
    /// Two pairs collapse: `.empty` and `.hidden` are both "nothing to say yet"
    /// (`.hidden` never reaches here — the caller drops those rows), and
    /// `.invalidCritical` and `.error` both mean the user cannot continue, which
    /// is what `.blocking` is for.
    private static func criterionState(_ result: UsernameValidationRuleResult) -> DashUIKit.CriterionState {
        switch result {
        case .empty, .hidden:
            return .pending
        case .loading:
            return .checking
        case .valid:
            return .met
        case .warning:
            return .warning
        case .invalid:
            return .failed
        case .invalidCritical, .error:
            return .blocking
        }
    }

    private var registrationRecoveryBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundColor(.dash.blue)
                .font(.system(size: 20))
            VStack(alignment: .leading, spacing: 4) {
                Text(String(
                    localized: "Finish your registration",
                    comment: "DashPay › Create username: title of the box shown when an earlier, already paid registration can be finished."))
                    .font(.subheadline.bold())
                    .foregroundColor(.dash.primaryText)
                Text(viewModel.isResumingUsername
                    ? String(localized: "Your identity is ready. Finish registering a username using its existing credits.",
                        comment: "DashPay › Create username: text of the box 'Finish your registration'. Credits = the identity's Dash Platform credits.")
                    : String(localized: "Your previous payment was found. Continue to finish creating the identity and username without paying again.",
                        comment: "DashPay › Create username: text of the box 'Finish your registration'. Identity = the user's account on the Dash network."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// Primary button label: registration recovery > direct listing
    /// purchase (priced) > plain Continue.
    private var primaryButtonText: String {
        if viewModel.hasPendingRegistrationRecovery {
            return String(localized: "Finish registration",
                comment: "DashPay › Create username and Home invitation card: button, a verb: finish a username registration that was already paid for.")
        }
        if viewModel.canPurchaseListedNameDirectly,
           let credits = viewModel.takenNameSalePriceCredits {
            return String(localized: "Buy for \((credits / 1_000).dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash",
                comment: "DashPay › Create username: main button, a verb: buy the username its owner has listed for sale. %@ = the price in Dash (e.g. 0.5).")
        }
        return String(localized: "Continue", comment: "Button, a verb: go on to the next step.")
    }

    /// Deadline as "Today 20:33"-style text (DWDateFormatter's relative
    /// short date + time). Testnet contest windows are minutes long, so
    /// the time matters; a locale-formatted full date alone would bury it.
    private static func contestDeadlineText(_ date: Date) -> String {
        let formatter = DWDateFormatter.sharedInstance
        return "\(formatter.shortStringFromDate(date)) \(formatter.timeOnly(from: date))"
    }

    /// Back leaves the companion pass first, and the screen only once there is
    /// no pass to leave: the requested name is already confirmed by then, so
    /// popping out would drop a decision the user has made rather than the
    /// screen they are on.
    private func goBack() {
        if isNamingInstantUsername {
            isNamingInstantUsername = false
            return
        }

        // Leaving the form ends the submission this link was captured for.
        clearPendingVerification()
        onBack()
    }

    /// Drops the proof-of-identity link held for this screen's current label.
    ///
    /// The bridge keeps it only to hand it to the coordinator with the
    /// submission; every way out of the flow that does not submit has to say
    /// so, or the next attempt at the same name inherits a link the user
    /// declined to publish.
    private func clearPendingVerification() {
        DWIdentityRegistrationBridge.shared.setPendingVerificationURL(
            nil,
            forLabel: viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A submission the user stopped at one of its questions, or that was
    /// refused: nothing it confirmed on the way — the top-up amount, the proof
    /// link, the answers to the warnings — carries over to the next one.
    private func abandonSubmission() {
        resumingLock = nil
        viewModel.discardConfirmedTopUp()
        clearPendingVerification()
    }

    /// Naming the instant companion, on the same screen Android returns to for
    /// it. Its own view, not a computed property here, because the button has
    /// to track `TemporaryUsernameFieldModel` — a nested `ObservableObject`,
    /// whose changes do not reach this view's `viewModel` subscription. Read
    /// from here, Continue stayed disabled after the name was found available
    /// and only woke up when something unrelated republished.
    private var instantUsernameForm: some View {
        InstantUsernameForm(
            temporaryField: viewModel.temporaryField,
            requestedUsername: viewModel.username,
            onContinue: {
                isTextInputFocused = false
                showConfirmRequest = true
            })
    }

    /// The contested-name disclosure, as a `SystemMessageView`.
    ///
    /// Four shapes, all in the same component so the row never changes its
    /// look mid-typing:
    ///
    /// - Not yet submitted: the designed line — the network will vote, and
    ///   when the result is due. No contest exists yet, so that deadline is a
    ///   projection from the network's own poll duration (see below).
    /// - A vote already running: the real deadline the network reports, and
    ///   whether a request can still join it.
    /// - Past the deadline: the result is being finalized.
    ///
    /// The last two keep warning styling — they qualify what submitting will
    /// do — while the plain case is information, so it takes the info mark.
    /// `See details` opens the voting explainer in every shape.
    private var contestedNameWarning: some View {
        let voteInProgress = viewModel.activeContestContenders != nil
        let title: String
        let body: String?
        var isWarning = false

        if voteInProgress, viewModel.activeContestHasEnded {
            title = String(localized: "Vote ended",
                comment: "DashPay › Create username: title of the callout under the username field when the masternode vote on this name has ended.")
            body = String(
                localized: "The masternode vote for this name has ended and the result is being finalized. Check back soon.",
                comment: "DashPay › Create username: text of the callout under the username field 'Vote ended'.")
            isWarning = true
        } else if voteInProgress, let endsAt = viewModel.activeContestEndsAt, viewModel.activeContestJoinClosed {
            title = String(localized: "Vote in progress",
                comment: "DashPay › Create username: title of the callout under the username field while masternodes are voting on who gets this name.")
            body = String(localized: "A masternode vote for this name is in progress — voting ends around \(Self.contestDeadlineText(endsAt)). New contenders can no longer join this vote.",
                comment: "DashPay › Create username: callout 'Vote in progress'. %@ = the date and time voting ends. Contenders = users who asked for the same name.")
            isWarning = true
        } else if voteInProgress, let endsAt = viewModel.activeContestEndsAt {
            title = String(localized: "Vote in progress",
                comment: "DashPay › Create username: title of the callout under the username field while masternodes are voting on who gets this name.")
            body = String(localized: "A masternode vote for this name is already in progress — voting ends around \(Self.contestDeadlineText(endsAt)). Submitting a request joins the vote as a contender.",
                comment: "DashPay › Create username: callout 'Vote in progress'. %@ = the date and time voting ends. Contender = a user asking for the same name.")
        } else if voteInProgress {
            title = String(localized: "Vote in progress",
                comment: "DashPay › Create username: title of the callout under the username field while masternodes are voting on who gets this name.")
            body = String(
                localized: "A masternode vote for this name is already in progress. Submitting a request joins the vote as a contender.",
                comment: "DashPay › Create username: text of the callout under the username field 'Vote in progress'. Contender = one of the users who asked for the same name.")
        } else if viewModel.isLockedContestedName {
            // The vote already happened and went to nobody. Everything below
            // projects a deadline for a vote that has yet to run, which for a
            // locked name promised a future result the network can never
            // deliver — and an invented date to go with it.
            title = String(localized: "This name is locked",
                comment: "DashPay › Create username: callout title; a masternode vote locked the name and nobody can register it. Adjective.")
            body = String(
                localized: "A masternode vote ended with this username locked, so nobody can register it. Choose a different one.",
                comment: "DashPay › Create username: text of the callout under the username field 'This name is locked'.")
            isWarning = true
        } else if let resultsBy = Self.projectedVotingDeadlineText() {
            // One sentence in the title slot, as designed — there is no
            // heading over it, the statement IS the message.
            title = String(localized: "The Dash network will vote on this username. Results by \(resultsBy).",
                comment: "DashPay › Create username: callout under the username field for a sought-after name. %@ = the date, or the date and time, the result is expected.")
            body = nil
        } else {
            title = String(localized: "The Dash network will vote on this username.",
                comment: "DashPay › Create username: callout under the username field for a sought-after name, when the result date is unknown.")
            body = nil
        }

        return DashUIKit.SystemMessageView(
            title: title,
            subtitle: body,
            icon: isWarning
                ? DashIcon.SystemMessage.warningTriangle.source
                : DashIcon.SystemMessage.infoRectSmall.source,
            backgroundColor: isWarning ? Color.dash.orangeAlpha10 : Color.dash.blueAlpha5,
            buttonName: String(localized: "See details",
                comment: "DashPay › Create username: button in the callout under the username field that opens the explanation of username voting."),
            onAction: { showVotingInfo = true },
            // A link, not a call to action: the message is not asking to be
            // acted on, it points at an explanation.
            buttonStyle: .plainBlue
        )
        .fixedSize(horizontal: false, vertical: true)
    }

    /// When a vote started now would be due, formatted for the disclosure.
    ///
    /// Before submission there is no contest to ask about, so this is the same
    /// conservative projection the submission path persists as its fallback:
    /// the protocol poll duration for the active network — 14 days on mainnet,
    /// 90 minutes on testnet. A testnet projection lands today, where a bare
    /// date says nothing, so that case carries the time as well.
    private static func projectedVotingDeadlineText() -> String? {
        guard let network = WalletEnvironment.network else { return nil }

        let deadline = DWContestedNameStatusService.fallbackVotingEndTime(
            submittedAt: Date(),
            network: network)
        return Calendar.current.isDateInToday(deadline)
            ? contestDeadlineText(deadline)
            : DWDateFormatter.sharedInstance.dateOnly(from: deadline)
    }

    /// Blue informational callout when the typed name is taken but its
    /// owner has listed it in the Username Marketplace. Three variants:
    /// buyable right here (under the ceiling, wallet covers it), listed
    /// at or above the direct-purchase ceiling (pointed at the
    /// marketplace, with the suggestion to pick another name for now),
    /// or listed but not currently affordable (plain pointer).
    private func forSaleHint(priceCredits: UInt64) -> some View {
        let priceText = (priceCredits / 1_000).dashAmount.formattedDashAmountWithoutCurrencySymbol
        let body: String
        if viewModel.canPurchaseListedNameDirectly {
            body = String(localized: "The owner of this username has listed it for \(priceText) Dash. You can buy it right now — the price is paid from your wallet balance.",
                comment: "DashPay › Create username: callout for a username that is taken but for sale. %@ = the price in Dash (e.g. 0.5).")
        } else if viewModel.listedNameExceedsDirectPurchaseLimit {
            body = String(localized: "The owner of this username has listed it for \(priceText) Dash. Purchases over \(CreateUsernameViewModel.directPurchaseMaxDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash must be made from the Username Marketplace — choose another username for now; you can decide on buying this one later.",
                comment: "DashPay › Create username: callout. First %@ = the name's price in Dash, second %@ = the largest price payable here, in Dash.")
        } else {
            body = String(localized: "The owner of this username has listed it in the Username Marketplace for \(priceText) Dash. You can buy it there instead.",
                comment: "DashPay › Create username: callout for a taken username for sale. %@ = the price in Dash. Username Marketplace is a screen's name.")
        }
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "tag.fill")
                .foregroundColor(.dash.blue)
                .font(.system(size: 20))
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "For sale", comment: "Create username: title of the note shown when the typed username is offered for sale by its owner, an adjective."))
                    .font(.subheadline.bold())
                    .foregroundColor(.dash.blue)
                Text(body)
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// A non-contested-only invitation, and the explainer behind its info
    /// control (Android: `invite_only_noncontested` + `UsernameTypesDialog`).
    private var nonContestedInvitationNote: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(String(localized: "You can only create a non-contested username using this invitation",
                comment: "DashPay › Create username with an invitation: hint and error. Non-contested = a name registered without a masternode vote."))
                .dashFont(.footnote)
                .foregroundColor(.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                showUsernameTypesInfo = true
            } label: {
                DashUIKit.InfoRoundIcon(size: 20, color: .dash.blueAlpha50)
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "What are contested and non-contested usernames?",
                comment: "DashPay › Create username: link and sheet title. Contested = names that go to a masternode vote; non-contested = the rest."))
        }
        .sheet(isPresented: $showUsernameTypesInfo) {
            DashUIKit.BottomSheet.selfSizing(
                showBackButton: .constant(false),
                fallback: 480
            ) {
                UsernameTypesInfoSheet { showUsernameTypesInfo = false }
            }
        }
    }

    /// Invitation-claim funding banner (invitation mode only).
    private var invitationFundingBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "envelope.open")
                .foregroundColor(.dash.blue)
                .font(.system(size: 20))
            Text(String(localized: "Your invitation pays the registration fee for this username.",
                comment: "DashPay › Create username with an invitation: note under the username field."))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.blue.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// Post-claim contact-bootstrap: resolve the `du` inviter and send
    /// them a request. The username is already registered — a failure
    /// here is reported (and re-sendable from Contacts) but never
    /// unwinds the claim.
    private func sendInviterContactRequest(_ inviter: String) {
        Task {
            inProgress = true
            defer { inProgress = false }
            do {
                switch try await DWInvitationService.shared.sendContactRequestToInviter(username: inviter) {
                case let .ended(outcome, inviterId):
                    inviterContactNotice = ContactActionNotice(
                        outcome: outcome, of: .request, contactId: inviterId, name: inviter.withoutDashSuffix)
                    if inviterContactNotice == nil { finish() }
                case .needsAgreement(let link):
                    inviterToReview = link
                    showInviterReviewQuestion = true
                }
            } catch {
                inviterContactErrorMessage = error.localizedDescription
            }
        }
    }

    /// Buy the listed name at its captured price. Mirrors
    /// `performSubmit`'s spinner discipline: `inProgress` keeps the
    /// screen alive across the PIN gate, funding, and the purchase
    /// itself; the outcome drives the purchase-success / error alert.
    private func performPurchase() {
        purchasedUsername = viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let lock = resumingLock
        resumingLock = nil
        Task {
            inProgress = true
            screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
            let outcome = await viewModel.purchaseListedUsername(name: purchasedUsername, resumingLock: lock)
            inProgress = false
            switch outcome {
            case .success:
                purchaseCompletionMessage = nil
                showPurchaseSuccess = true
            case .completedInOriginalContext(let message):
                purchaseCompletionMessage = message
                showPurchaseSuccess = true
            case .cancelled:
                break
            case .submittedUnconfirmed(let message):
                screenLockedAfterAuth = true
                registrationRefusalTitle = String(localized: "Confirmation pending",
                    comment: "Title of the warning when a payment, purchase or registration was sent but its result is not confirmed yet.")
                registrationErrorMessage = message
            case .failure(let message):
                viewModel.refreshRegistrationRecoveryState()
                registrationErrorMessage = message
            case .needsCoinConsolidation(let check):
                viewModel.refreshRegistrationRecoveryState()
                coinConsolidationCheck = check
            case .refusedBesideUnfinishedLocks(let refusal):
                viewModel.refreshRegistrationRecoveryState()
                refusedPurchase = true
                unfinishedLocksRefusal = refusal
            case .submittedForVoting:
                // A purchase never enters a vote; the outcome enum is shared
                // with registration, this arm is unreachable.
                break
            }
        }
    }

    /// Confirmation handler for both of the contested-name sheet's
    /// submit buttons (`temporaryUsername` nil = "without a temporary
    /// username"). The sheet can sit open across the join-window
    /// boundary, so re-check at the moment of confirmation: a submission
    /// the network would refuse is replaced by a fresh availability
    /// answer (which shows the join-closed state) instead of a
    /// broadcast failure.
    /// What `Confirm` does depends on which name it just confirmed.
    ///
    /// - The instant companion: both names go in together.
    /// - The requested name with a companion already named: same.
    /// - The requested name on its own: offer the companion first. Android
    ///   asks at exactly this moment too, which is why the offer is a second
    ///   sheet rather than a section of the first.
    /// - The requested name for an identity that already owns a name: no
    ///   offer. A companion exists to give the user a name while the vote
    ///   runs, and this one has one — after a lost contest, typically the
    ///   companion from that round. Android skips it the same way
    ///   (`hasSecondaryName()`).
    private func confirmRequestAccepted() {
        // What the sheet showed, before a later balance refresh can move it.
        // For a new identity it is the funding, which also caps an identity
        // the create path ends up reusing.
        viewModel.captureConfirmedTopUp(
            shownDuffs: confirmationAmountDuffs,
            isCompanionPass: isNamingInstantUsername)
        if isNamingInstantUsername {
            sheetFollowUp = .submit(temporaryUsername: viewModel.temporaryField.trimmedText)
        } else if identityOwnsUsername {
            sheetFollowUp = .submit(temporaryUsername: nil)
        } else {
            sheetFollowUp = .offerInstantUsername
        }
        showConfirmRequest = false
    }

    private var identityOwnsUsername: Bool {
        let identity = DWCurrentUserIdentityInfo.shared
        return identity.hasIdentity && !identity.usernames.isEmpty
    }

    /// Runs whatever the sheet that just closed asked for. Called from the
    /// sheets' `onDismiss`, which is the first moment UIKit will present
    /// anything else — including the PIN host.
    private func runSheetFollowUp() {
        guard let followUp = sheetFollowUp else {
            // Dismissed with nothing queued behind it — the user swiped the
            // offer or the verify screen away rather than answering it.
            clearPendingVerification()
            return
        }
        sheetFollowUp = nil

        switch followUp {
        case .verifyIdentity:
            showVerifyIdentity = true
        case .confirmRequest:
            showConfirmRequest = true
        case .offerInstantUsername:
            showCreateInstantOffer = true
        case .nameInstantUsername:
            viewModel.temporaryField.seedSuggestion(from: viewModel.username)
            isNamingInstantUsername = true
        case .submit(let temporaryUsername):
            confirmContestedSubmission(temporaryUsername: temporaryUsername)
        }
    }

    /// What the confirmation shows: what actually leaves the chosen source.
    /// A new identity is funded with the full contested minimum, and its
    /// companion costs nothing more. An existing identity is not created
    /// again: it is topped up by its shortfall for the final name count —
    /// the requested pass shows the top-up for that name alone, the companion
    /// pass what the second name adds — and the contest fund, paid from its
    /// credits, is stated beside it (`identityPaidContestFeeDuffs`).
    private var confirmationAmountDuffs: UInt64 {
        if let single = existingIdentityTopUpDuffs(nameCount: 1) {
            guard isNamingInstantUsername else { return single }
            // What the second name adds over the figure confirmed for the
            // requested one, so the two sheets sum to the two-name top-up as it
            // stands now.
            let total = existingIdentityTopUpDuffs(nameCount: 2) ?? single
            let base = viewModel.requestedTopUpCeilingDuffs ?? single
            return total > base ? total - base : 0
        }
        if isNamingInstantUsername { return 0 }
        if DWCurrentUserIdentityInfo.shared.hasIdentity {
            // An identity with no top-up route here (an invitation claim)
            // registers on what it holds: only the contest fund is at stake.
            return viewModel.contestedFee.fundDuffs
        }
        return viewModel.newIdentityFundingDuffs(isContested: true)
    }

    /// The top-up the confirmation states for an existing identity, or nil
    /// when none can happen (new identity, invitation claim).
    private func existingIdentityTopUpDuffs(nameCount: UInt64) -> UInt64? {
        guard !viewModel.isInvitationMode else { return nil }
        return viewModel.existingIdentityTopUpDuffs(isContested: true, nameCount: nameCount)
    }

    private func confirmContestedSubmission(temporaryUsername: String?) {
        showConfirmRequest = false
        showCreateInstantOffer = false
        isNamingInstantUsername = false
        if viewModel.activeContestContenders != nil, viewModel.activeContestJoinClosed {
            viewModel.refreshRegistrationRecoveryState()
            return
        }
        performSubmit(temporaryUsername: temporaryUsername)
    }

    /// A plain name on an existing identity that needs a top-up asks for the
    /// amount and source first; otherwise it submits straight away.
    private func submitPlainName() {
        let topUp = viewModel.isInvitationMode
            ? nil
            : viewModel.existingIdentityTopUpDuffs(isContested: false, nameCount: 1)
        if let topUp, topUp > 0 {
            // The alert's Confirm answers the source question, so it names
            // the source that question would.
            guard let source = sourceToName(nameCount: 1) else {
                refuseSubmission(Self.noPayableSourceMessage)
                return
            }
            // Shielded has its own alert, with the fee; `performSubmit` shows it.
            if source == .shielded {
                performSubmit(agreedSource: source)
                return
            }
            pendingPlainTopUp = PlainTopUp(duffs: topUp, source: source)
            showPlainTopUp = true
            return
        }
        // No alert, but still a ceiling, so the coordinator never runs a top-up
        // nobody saw: none needed (0), or — with no identity known — the new
        // identity's funding the cost rule states, which also caps an identity
        // the create path turns out to reuse.
        if !viewModel.isInvitationMode {
            viewModel.captureConfirmedTopUp(
                shownDuffs: topUp ?? viewModel.newIdentityFundingDuffs(isContested: false),
                isCompanionPass: false)
        }
        performSubmit()
    }

    /// What the amount alerts say a top-up moves, and from which balance.
    private func topUpMessage(duffs: UInt64, source: DWIdentityFundingSource) -> String {
        String(localized: "Registering “\(viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines))” first moves \(duffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH from your \(Self.sourceName(source)) to your identity’s credits.", comment: "DashPay › Create username › Top up alert: text. First %@ = the username, second %@ = an amount in Dash, third %@ = the source balance's name.")
    }

    /// The pool fee of a top-up from Shielded and what leaves the balance.
    private static func shieldedCostMessage(_ price: CreateUsernameViewModel.ShieldedTopUpPrice) -> String {
        let fee = PlatformWithdrawalAmountPolicy.minimumDuffs(price.feeCredits)
            .dashAmount.formattedDashAmountWithoutCurrencySymbol
        let total = price.totalDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
        return String(
            localized: "The network fee is \(fee) DASH, so \(total) DASH leaves your Shielded balance.",
            comment: "DashPay › Create username › Top up alert, when the Shielded balance pays: text. First %@ = the network fee, second %@ = the top-up and the fee together, both numbers of Dash.")
    }

    /// Prices the top-up from Shielded and asks to confirm it. The spinner
    /// holds Continue off meanwhile.
    private func askShieldedTopUp(temporaryUsername: String?, nameCount: UInt64) {
        inProgress = true
        Task {
            let pricing = await viewModel.priceShieldedTopUp(nameCount: nameCount)
            inProgress = false
            // The screen left meanwhile, as in `afterAlertDismissal`.
            guard isOnScreen else {
                abandonSubmission()
                return
            }
            switch pricing {
            case .priced(let price):
                shieldedTopUpQuestion = ShieldedTopUpQuestion(price: price, temporaryUsername: temporaryUsername)
                showShieldedTopUp = true
            case .refused(let message):
                refuseSubmission(message)
            }
        }
    }

    /// A source as the privacy page names it.
    private static func sourceName(_ source: DWIdentityFundingSource) -> String {
        switch source {
        case .core: return String(localized: "Dash balance",
            comment: "Create username: option title and name of the paying balance in a sentence. Dash balance = the normal (not Shielded) balance.")
        case .platformPayment: return String(localized: "Platform balance",
            comment: "DashPay › Create username: name of the Platform balance, inserted into a sentence ('moves 0.1 DASH from your Platform balance').")
        case .shielded: return String(localized: "Shielded balance",
            comment: "DashPay › Create username: name of the private Shielded balance, inserted into a sentence ('moves 0.1 DASH from your Shielded balance to your identity').")
        case .invitation: return String(localized: "Dash balance",
            comment: "Create username: option title and name of the paying balance in a sentence. Dash balance = the normal (not Shielded) balance.")
        @unknown default: return String(localized: "Dash balance",
            comment: "Create username: option title and name of the paying balance in a sentence. Dash balance = the normal (not Shielded) balance.")
        }
    }

    /// Continue's routing. The paying source is settled later, in
    /// `performSubmit` (asked there when the form picked it itself).
    private func beginContinue() {
        if viewModel.canPurchaseListedNameDirectly {
            showPurchaseConfirmation = true
        } else if viewModel.isContestedCandidate {
            // The verification offer comes first, as on
            // Android: a link published with the request is
            // what masternode owners weigh, and after the
            // submission that window is already narrower.
            showVerifyOffer = true
        } else {
            submitPlainName()
        }
    }

    /// The typed name may be registered or bought.
    private var canStart: Bool {
        viewModel.uiState.canContinue || viewModel.canPurchaseListedNameDirectly
    }

    /// The payment `UnfinishedLocksWarningSheet` was up for, from its start:
    /// its amounts and the PIN are asked for again.
    private func startRefusedPaymentAgain() {
        if refusedPurchase {
            performPurchase()
        } else if canStart {
            beginContinue()
        } else {
            // An empty form has nothing to start: the user names it first.
            continuesOnceChecked = !viewModel.username.isEmpty
        }
    }

    /// A paid registration lock pays for the submission: the one the user
    /// chose to finish, or the one the registration finds itself.
    private var resumesPaidLock: Bool {
        resumingLock != nil || viewModel.registrationRecovery == .pendingCoreAssetLock
    }

    /// The source a question or the amount alert names for `nameCount`
    /// names. A privacy-page pick stands — `performSubmit` refuses it if it
    /// cannot pay, rather than switch away from it. Otherwise the form's pick,
    /// else the first viable source in privacy order, that can pay for them:
    /// the auto-pick judges one name. nil when none can.
    private func sourceToName(nameCount: UInt64) -> DWIdentityFundingSource? {
        if didUserPickFundingSource { return payingSource(agreed: nil) }
        return viewModel.firstPayableSource(
            of: [payingSource(agreed: nil)] + viableFundingSources, nameCount: nameCount)
    }

    private static var noPayableSourceMessage: String {
        String(
            localized: "None of your balances can pay for this request right now.",
            comment: "Usernames: confirm the funding source")
    }

    /// Stops a submission before anything is sent and says why.
    private func refuseSubmission(_ message: String) {
        abandonSubmission()
        registrationRefusalTitle = String(localized: "Nothing was sent", comment: "Usernames: confirm the funding source")
        registrationErrorMessage = message
    }

    /// Runs `action` once the alert whose button called it has gone. What
    /// follows can present something itself — the error alert, the PIN host —
    /// and a presentation requested while an alert is still animating out is
    /// dropped. `.alert` has no `onDismiss`.
    ///
    /// The wait is a fixed delay — the alert's dismissal animation, with
    /// margin. The spinner holds Continue off meanwhile, so a second tap
    /// cannot start a parallel chain, and nothing runs once the screen is gone.
    private func afterAlertDismissal(_ action: @escaping () -> Void) {
        inProgress = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            inProgress = false
            // The screen left meanwhile: what the step would have submitted
            // is abandoned, not left for the next visit to pick up.
            guard isOnScreen else {
                abandonSubmission()
                return
            }
            action()
        }
    }

    /// The source that pays for a submission: Core while a paid Core lock is
    /// resumed, else the source the user agreed to, else the form's pick.
    private func payingSource(agreed agreedSource: DWIdentityFundingSource?) -> DWIdentityFundingSource {
        resumesPaidLock ? .core : (agreedSource ?? fundingSource)
    }

    private static func sourceQuestionTitle(_ source: DWIdentityFundingSource) -> String {
        switch source {
        case .platformPayment: return String(localized: "Pay from your Platform balance?", comment: "Usernames: confirm the funding source")
        case .shielded: return String(localized: "Pay from your Shielded balance?", comment: "Usernames: confirm the funding source")
        default: return String(localized: "Pay from your Dash balance?", comment: "Usernames: confirm the funding source")
        }
    }

    /// Encapsulates the submit-to-bridge dance so the direct Continue
    /// path and the contested sheet's confirmation can share the code.
    /// Writes the funding-source pick into the bridge right before
    /// submit. The bridge resets to `.core` on every terminal phase, so
    /// a stale picker value can't leak into a future attempt; this
    /// single write is the only synchronization needed.
    /// `agreedSource` is the source the user agreed to at the source question;
    /// nil until it was asked, or when it need not be.
    /// `confirmedShieldedTopUp` is what the user confirmed at the Shielded
    /// top-up alert; nil until it was shown.
    private func performSubmit(
        temporaryUsername: String? = nil, agreedSource: DWIdentityFundingSource? = nil,
        confirmedShieldedTopUp: CreateUsernameViewModel.ShieldedTopUpPrice? = nil
    ) {
        // Another registration is running (started from Identities or an
        // invitation): refuse before touching the bridge state it still reads
        // — the funding source, top-up ceiling and companion it was given.
        if DWIdentityRegistrationCoordinator.shared.isAttemptActive {
            refuseSubmission(DWIdentityRegistrationCoordinator.CoordinatorError.alreadyInFlight.localizedDescription)
            return
        }
        let nameCount: UInt64 = temporaryUsername == nil ? 1 : 2
        viewModel.refreshCoreSpendable()
        var agreedSource = agreedSource
        // Asked here, right before paying, so it names the source that pays.
        if agreedSource == nil, !resumesPaidLock,
           viewModel.fundingSourceNeedsConfirmation(nameCount: nameCount, sourcePickedByUser: didUserPickFundingSource) {
            // The auto-pick judges one name; ask about a source that can pay
            // for the names actually submitted, in the same privacy order.
            guard let payable = sourceToName(nameCount: nameCount) else {
                refuseSubmission(Self.noPayableSourceMessage)
                return
            }
            // The alert with a Shielded top-up's price names the source itself.
            guard viewModel.needsShieldedTopUp(source: payable, nameCount: nameCount) else {
                sourceQuestion = SourceQuestion(source: payable, temporaryUsername: temporaryUsername)
                showSourceQuestion = true
                return
            }
            agreedSource = payable
        }
        let payingSource = payingSource(agreed: agreedSource)
        // Whatever chose it — the privacy page, the question, the amount
        // alert — the source must still cover these names, or the request
        // would fail after the PIN. A resumed Core lock is already paid.
        if !viewModel.isInvitationMode, !resumesPaidLock,
           !viewModel.canPay(from: payingSource, nameCount: nameCount) {
            refuseSubmission(String(
                localized: "The chosen balance can't pay for this request. Check your balances and try again.",
                comment: "Usernames: confirm the funding source"))
            return
        }
        if !resumesPaidLock,
           let excess = viewModel.fundingExceedingConfirmation(source: payingSource, nameCount: nameCount) {
            refuseSubmission(DWIdentityRegistrationCoordinator.CoordinatorError
                .topUpExceedsConfirmed(neededDuffs: excess.neededDuffs, confirmedDuffs: excess.confirmedDuffs)
                .localizedDescription)
            return
        }
        if viewModel.hasPendingShieldedTopUp(nameCount: nameCount) {
            refuseSubmission(DWIdentityRegistrationCoordinator.CoordinatorError
                .shieldedTopUpPending.localizedDescription)
            return
        }
        if confirmedShieldedTopUp == nil, viewModel.needsShieldedTopUp(source: payingSource, nameCount: nameCount) {
            askShieldedTopUp(temporaryUsername: temporaryUsername, nameCount: nameCount)
            return
        }
        if !viewModel.isInvitationMode {
            // An identity that already exists — resumed or not — is topped up
            // from this source when it holds less than the name needs, so the
            // pick matters on that path too.
            DWIdentityRegistrationBridge.shared.preferredFundingSource = payingSource
            // The top-up the user confirmed — on the contested sheets or the
            // plain name's amount alert — is the most the coordinator may move
            // without asking again; captured on Confirm, not recalculated here.
            // None confirmed means none allowed: the coordinator refuses a
            // top-up it was not given an amount for.
            DWIdentityRegistrationBridge.shared.authorizedTopUpDuffs = viewModel.takeConfirmedTopUpCeiling()
            DWIdentityRegistrationBridge.shared.authorizedShieldedFeeCredits = confirmedShieldedTopUp?.feeCredits
            DWIdentityRegistrationBridge.shared.resumingRegistrationLock = resumingLock
        }
        resumingLock = nil
        // Every submission except an invitation claim reports its progress on
        // the More row and this screen steps aside straight after the PIN.
        // A contested one used to stay here to the end for its voting
        // explanation; that explanation now lives on the row and behind
        // "Request details", so keeping the screen up only hid the progress
        // the user came to watch. An invitation claim still holds the screen:
        // it carries the inviter contact request afterwards, which has nowhere
        // else to go.
        let handsOffToStatusRow = !viewModel.isInvitationMode
        Task {
            // `inProgress` keeps the Continue spinner up across the PIN gate.
            // Where the screen hands off, that is all it still does; otherwise
            // it also holds the screen alive for the whole registration and the
            // bridge completion resolves the outcome at the terminal phase.
            inProgress = true
            screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
            var didHandOff = false
            let outcome = await viewModel.submitUsernameRequest(temporaryUsername: temporaryUsername) {
                isTextInputFocused = false
                if handsOffToStatusRow {
                    // Fires once the registration is actually running: on the
                    // coordinator's `.inFlight`, which is reached only after
                    // the PIN prompt was answered. The work itself lives in
                    // the app-scoped coordinator and outlives this screen.
                    didHandOff = true
                    // The label the registration actually went out under, not
                    // a second normalization of the field: the two must name
                    // the same attempt or the row reports an interruption for
                    // a registration that is running.
                    JoinDashPayViewModel.markRegistrationHandedOff(
                        username: viewModel.submittedRegistrationUsername
                            ?? viewModel.username.trimmingCharacters(in: .whitespacesAndNewlines))
                    handOffToStatusRow()
                } else {
                    screenLockedAfterAuth = true
                }
            }
            inProgress = false

            // The Home row owns the outcome now; alerts from a dismissed screen
            // would either be invisible or land on top of Home. A PIN
            // cancellation cannot follow the handoff: it fires on `.inFlight`,
            // which both paths reach only after authorization.
            guard !didHandOff else { return }

            switch outcome {
            case .success:
                showSuccess = true
            case .completedInOriginalContext(let message):
                purchaseCompletionMessage = message
                showPurchaseSuccess = true
            case let .submittedForVoting(registeredTemporary, temporaryError):
                registeredTemporaryUsername = registeredTemporary
                failedTemporaryUsername = temporaryError != nil ? temporaryUsername : nil
                showVotingSubmitted = true
            case .cancelled:
                screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
                break // user backed out of the PIN — stay on screen, allow retry
            case .submittedUnconfirmed(let message):
                screenLockedAfterAuth = true
                registrationRefusalTitle = String(localized: "Confirmation pending",
                    comment: "Title of the warning when a payment, purchase or registration was sent but its result is not confirmed yet.")
                registrationErrorMessage = message
            case .failure(let message):
                viewModel.refreshRegistrationRecoveryState()
                registrationErrorMessage = message
            case .needsCoinConsolidation(let check):
                viewModel.refreshRegistrationRecoveryState()
                screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
                coinConsolidationCheck = check
            case .refusedBesideUnfinishedLocks(let refusal):
                viewModel.refreshRegistrationRecoveryState()
                screenLockedAfterAuth = viewModel.purchaseSubmissionUnconfirmed
                refusedPurchase = false
                unfinishedLocksRefusal = refusal
            }
        }
    }

    /// Post-submit copy for a contested name. The deadline is a conservative
    /// submission-time estimate until Platform indexes the contest and
    /// `checkPendingContestResolution` swaps in `ContestVoteState.endTime`,
    /// hence "around". Falls back to the date-less wording when no pending
    /// bookmark exists rather than inventing a deadline.
    private var votingSubmittedMessage: String {
        var message: String
        if let endTime = DWContestedNameStatusService.shared.pendingVotingEndTime {
            message = String(localized: "“\(viewModel.username)” has been submitted for voting. It is not registered to you yet. Voting ends around \(DWDateFormatter.sharedInstance.dateAndTime(from: endTime)) — we will notify you with the result.",
                comment: "DashPay › Create username: text of the alert 'Username submitted'. First %@ = the requested username, second %@ = the date and time voting ends.")
        } else {
            message = String(localized: "“\(viewModel.username)” has been submitted for voting. It is not registered to you yet. We will notify you when voting ends.",
                comment: "DashPay › Create username: text of the alert 'Username submitted'. %@ = the requested username.")
        }
        // Companion-name outcome from the same flow: registered (the
        // user is reachable right away, and keeps the name past the
        // vote) or requested-but-failed (partial outcome — the contested
        // submission itself succeeded).
        if let temporary = registeredTemporaryUsername {
            message += " " + String(localized: "In the meantime you are reachable at “\(temporary)”, which is yours to keep. If the vote awards you “\(viewModel.username)”, you will be reachable at both usernames.",
                comment: "DashPay › Create username › Username submitted: second sentence. First %@ = the instant username, second %@ = the requested one.")
        } else if let failed = failedTemporaryUsername {
            message += " " + String(localized: "Your temporary username “\(failed)” could not be registered. You can register another username later.",
                comment: "DashPay › Create username: second sentence of the alert 'Username submitted'. %@ = the instant username that failed.")
        }
        return message
    }

    /// Viable funding sources in privacy-descending priority order.
    /// Shielded leads: it is the default whenever its readiness gates
    /// (funding, maturity, pool minimum) all pass.
    private var viableFundingSources: [DWIdentityFundingSource] {
        var sources: [DWIdentityFundingSource] = []
        if viewModel.hasReadyShieldedFunding {
            sources.append(.shielded)
        }
        // Not gated on advanced mode: a retry or recovery of a Platform-funded
        // attempt must still finish here. Without advanced mode, though, the
        // balance the user can see comes first, so a form opened with no pick
        // (a retry from Request details) is not paid from one they cannot.
        let platform = viewModel.hasMinimumRequiredPlatformBalance
        let core = viewModel.hasMinimumRequiredCoreBalance
        if viewModel.isAdvancedMode {
            if platform { sources.append(.platformPayment) }
            if core { sources.append(.core) }
        } else {
            if core { sources.append(.core) }
            if platform { sources.append(.platformPayment) }
        }
        return sources
    }

    /// Keep `fundingSource` pointing at a viable source. With no choice
    /// carried in from the privacy page, pin to the highest-priority viable
    /// source (`viableFundingSources`' order); with one, never override it.
    private func syncFundingSourceToViableSource() {
        defer { viewModel.setActiveFundingSource(fundingSource) }

        let viable = viableFundingSources
        guard let preferred = viable.first else {
            // Nothing viable — leave the selection alone; the Continue
            // button is disabled by the cost rule anyway.
            return
        }

        // A privacy-page pick stands, affordable or not. The form has no picker
        // and asks only about a source it picked itself, so a quiet switch
        // away from the user's pick would go unannounced: a user who chose Shielded and then typed a contested name
        // its pool cannot cover would be funded from Core, linking the
        // identity to transparent funds they declined. Holding the pick lets
        // the cost rule fail against it and keeps Continue disabled; changing
        // it is the user's move, back on the privacy page, which asks for the
        // transparent balance too rather than picking one.
        if didUserPickFundingSource { return }
        fundingSource = preferred
    }

    private func getMessageForBlockedRule() -> String {
        // States set by `CreateUsernameViewModel.checkIfBlocked` (the real
        // debounced DPNS availability check). The first four strings reuse
        // the exact legacy literals from DWCheckExistenceUsernameValidationRule
        // so translations stay unified.
        switch viewModel.uiState.usernameBlockedRule {
        case .loading:
            return String(localized: "Validating username…",
                comment: "DashPay › Create username: status in the checklist under the username field while the app checks whether the name is free.")
        case .valid:
            return String(localized: "Username available",
                comment: "DashPay › Create username: status in the checklist under the username field; nobody has registered this name yet.")
        case .invalidCritical:
            // A locked contest is not "taken" — nobody owns the name, and
            // nobody can. Saying "taken" would send the user off to wait for
            // it to free up, which never happens.
            if viewModel.isLockedContestedName {
                return String(
                    localized: "Username locked by masternode vote — it cannot be registered",
                    comment: "DashPay › Create username: status in the checklist under the username field for a name a masternode vote has locked.")
            }
            // Mid-vote with the join window closed — also not "taken":
            // the vote decides the owner, and no request can be made
            // until it resolves. The orange callout carries the detail.
            if viewModel.activeContestContenders != nil {
                return String(
                    localized: "Username is in a network vote — new contenders can no longer join",
                    comment: "DashPay › Create username: status in the checklist under the username field. Contenders = users who asked for the same name.")
            }
            return String(localized: "Username taken", comment: "DashPay › Create username: status in the checklist under the username field; someone else already owns this name.")
        case .error:
            return String(localized: "Validating username failed",
                comment: "DashPay › Create username: status in the checklist under the username field when the check whether the name is free could not finish.")
        case .warning:
            // The user's own contested submission — taken on-chain while
            // masternode voting decides the owner.
            return String(localized: "Username is in voting. You will be notified when voting ends.",
                comment: "DashPay › Create username: status in the checklist under the username field for the name the user already sent to a vote.")
        case .empty, .invalid, .hidden:
            return "" // rule row is hidden for these states
        }
    }
}

// MARK: - One-line input

extension Binding where Value == String {
    /// This text for a field that wraps (`AddressFieldView`), where the return
    /// key types a line break instead of submitting: line breaks are left out
    /// of the text, and one in the input calls `onReturn`.
    func onOneLine(onReturn: @escaping () -> Void) -> Binding<String> {
        Binding(
            get: { wrappedValue },
            set: { input in
                let line = input.filter { !$0.isNewline }
                wrappedValue = line
                if line != input { onReturn() }
            })
    }
}

// MARK: - TemporaryUsernameField

/// Field + single validation rule row for a temporary-username field, bound to
/// a `TemporaryUsernameFieldModel`. Shared by the contested confirmation sheet
/// above and `UsernameRequestStatusScreen`'s register section so the two
/// surfaces render the same rules.
///
/// The same field and the same rule row as the main form, so the companion pass
/// does not look like a different screen — but no card: this one already sits
/// inside a bottom sheet, and a card inside a sheet is a second surface for no
/// reason.
struct TemporaryUsernameField: View {
    @ObservedObject var model: TemporaryUsernameFieldModel
    @State private var isFocused = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.AddressFieldView(
                text: $model.text.onOneLine { isFocused = false },
                label: String(localized: "Temporary username", comment: "DashPay › Create username › Instant username: label of the text field for the second username, one registered at once without a vote."),
                placeholder: String(localized: "Enter a username", comment: "DashPay › Create username: placeholder of the username text field."),
                hasError: ruleResult == .invalid || ruleResult == .invalidCritical || ruleResult == .error,
                isFocused: $isFocused)
                .submitLabel(.done)

            if ruleResult != .hidden {
                DashUIKit.Criteria([
                    DashUIKit.Criterion(
                        id: "temporary-username",
                        text: ruleText,
                        state: Self.criterionState(ruleResult)),
                ])
                .padding(.top, 20)
            }
        }
    }

    /// Same mapping as the main form's — see
    /// `CreateUsernameView.criterionState(_:)` for why the pairs collapse.
    private static func criterionState(_ result: UsernameValidationRuleResult) -> DashUIKit.CriterionState {
        switch result {
        case .empty, .hidden: return .pending
        case .loading: return .checking
        case .valid: return .met
        case .warning: return .warning
        case .invalid: return .failed
        case .invalidCritical, .error: return .blocking
        }
    }

    private var ruleResult: UsernameValidationRuleResult {
        switch model.check {
        case .empty:
            return .hidden
        case .invalidLength, .invalidCharacters, .stillContested:
            return .invalid
        case .checking:
            return .loading
        case .available:
            return .valid
        case .taken:
            return .invalidCritical
        case .error:
            return .error
        }
    }

    private var ruleText: String {
        switch model.check {
        case .empty:
            return ""
        case .invalidLength:
            return String(localized: "Between 3 and 23 characters", comment: "DashPay › Create username: rule in the checklist under the username field, about the name's length.")
        case .invalidCharacters:
            return String(localized: "Letter, numbers and hyphens only",
                comment: "DashPay › Create username: rule in the checklist under the username field; the name may contain only letters, digits and hyphens.")
        case .stillContested:
            return String(
                localized: "This username would also require voting — try adding a digit between 2 and 9",
                comment: "DashPay › Create username › Instant username: rule in the checklist; the typed name is also sought-after and needs a vote.")
        case .checking:
            return String(localized: "Validating username…",
                comment: "DashPay › Create username: status in the checklist under the username field while the app checks whether the name is free.")
        case .available:
            return String(localized: "Username available",
                comment: "DashPay › Create username: status in the checklist under the username field; nobody has registered this name yet.")
        case .taken:
            return String(localized: "Username taken", comment: "DashPay › Create username: status in the checklist under the username field; someone else already owns this name.")
        case .error:
            return String(localized: "Validating username failed",
                comment: "DashPay › Create username: status in the checklist under the username field when the check whether the name is free could not finish.")
        }
    }
}

/// Companion-naming pass of the create-username screen.
///
/// `@ObservedObject` on the field is the point of the type: the availability
/// check publishes on it, and Continue is gated on that check.
private struct InstantUsernameForm: View {
    @ObservedObject var temporaryField: TemporaryUsernameFieldModel
    /// The contested name already confirmed, quoted in the explanation. Fixed
    /// here — this pass names the companion, not the request.
    let requestedUsername: String
    let onContinue: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                DashUIKit.TopIntroView(
                    title: String(localized: "Create an instant username",
                        comment: "DashPay › Create username: title of the instant username offer, a second name registered at once without a masternode vote."),
                    mainDescription: String(localized: "While “\(requestedUsername)” is out for a vote it does not belong to you yet and other users cannot find you by it. This username works right away and stays yours whatever the vote decides.",
                        comment: "DashPay › Create username › Instant username: text under the title. %@ = the requested username that goes to the vote."))
                    .padding(.top, 12)

                TemporaryUsernameField(model: temporaryField)
                    .padding(.top, 20)

                DashButton(
                    text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                    isEnabled: temporaryField.check == .available,
                    action: onContinue
                )
                .padding(.top, 20)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Always draggable, not only when the content overflows: this screen
        // is short enough to fit above the keyboard, and a scroll view that
        // cannot move gives no way to drag the keyboard away.
        .scrollBounceBehavior(.always)
        .scrollDismissesKeyboard(.interactively)
    }
}


extension CreateUsernameViewModel.ShieldedCostBlocker {
    /// The cost row's text and mark. The maturity window is at most a few
    /// hours, so a resting note is ready today or tomorrow.
    func criterion(
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> (text: String, state: DashUIKit.CriterionState) {
        switch self {
        case .resting(let readyAt):
            let time = DWDateFormatter.sharedInstance.timeOnly(from: readyAt)
            let format = calendar.isDate(readyAt, inSameDayAs: now) || readyAt < now
                ? String(localized: "Your recently shielded Dash can be used for this username at %@",
                    comment: "DashPay › Create username: requirement; recently shielded (private) Dash is not usable yet. %@ = a time today (e.g. 14:30).")
                : String(localized: "Your recently shielded Dash can be used for this username tomorrow at %@",
                    comment: "DashPay › Create username: requirement; recently shielded (private) Dash is not usable yet. %@ = a time tomorrow (e.g. 09:15).")
            return (String.localizedStringWithFormat(format, time), .pending)

        case .short(let shortfallDuffs):
            let amount = shortfallDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
            let format = String(
                localized: "Add %@ Dash to your Shielded balance to create this username",
                    comment: "DashPay › Create username: requirement in the checklist when the private Shielded balance is too low. %@ = the missing amount in Dash (e.g. 0.05).")
            return (String.localizedStringWithFormat(format, amount), .failed)

        case .poolTooSmall(let current):
            return (CreateUsernameViewModel.shieldedPoolTooSmallMessage(current: current), .pending)
        }
    }
}
